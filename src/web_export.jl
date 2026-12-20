# --------------------------------------------------------------------------
# Browser/WebGL export for interactive examples.
#
# The exporter serializes Diff3D.jl scene objects into a standalone HTML file
# with a small generic WebGL runtime. Scene construction, geometry generation,
# materials, transforms, instancing, and keyframe clips come from Diff3D.jl.
# --------------------------------------------------------------------------

struct WebGLExportCase
    id::String
    title::String
    subtitle::String
    scene::Scene
    target::Vec3{Float64}
    radius::Float64
    height::Float64
    fov::Float64
    tone_mapping::Symbol
    tone_exposure::Float64
    output_color_space::Symbol
    animations::Vector{AnimationClip}
    clipping_planes::Vector{Plane{Float64}}
    camera::Union{Nothing, AbstractCamera, ArrayCamera}
end

const _WEB_EMPTY_MAT4S = Mat4{Float64}[]
const _WEB_EMPTY_COLOR3S = Color3{Float64}[]
const _WEB_EMPTY_INTS = Int[]
const _WEB_EMPTY_BOOLS = Bool[]
const _WEB_EMPTY_LOD_PATH = Tuple{Int,Int}[]
const _WEB_EMPTY_ID_SET = Set{Int}()

@noinline function _throw_web_case_parameter(label::String, requirement::String)
    throw(ArgumentError("WebGLExportCase $label must be $requirement"))
end

function _web_case_finite(value::Real, label::String)
    value isa Bool && _throw_web_case_parameter(label, "finite")
    out = Float64(value)
    isfinite(out) || _throw_web_case_parameter(label, "finite")
    return out
end

function _web_case_positive(value::Real, label::String)
    value isa Bool && _throw_web_case_parameter(label, "finite and positive")
    out = Float64(value)
    isfinite(out) && out > 0.0 ||
        _throw_web_case_parameter(label, "finite and positive")
    return out
end

function _web_case_fov(value::Real)
    value isa Bool &&
        _throw_web_case_parameter("fov", "finite and between 0 and pi radians")
    out = Float64(value)
    isfinite(out) && 0.0 < out < Float64(pi) ||
        _throw_web_case_parameter("fov", "finite and between 0 and pi radians")
    return out
end

@noinline _throw_web_case_vec3(label::String) =
    throw(ArgumentError("WebGLExportCase $label must be a finite Vec3"))

function _web_case_vec3(value::Vec3, label::String)
    out = Vec3(Float64(value.x), Float64(value.y), Float64(value.z))
    isfinite(out.x) && isfinite(out.y) && isfinite(out.z) ||
        _throw_web_case_vec3(label)
    return out
end

_web_case_vec3(value, label::String) = _throw_web_case_vec3(label)

@noinline function _throw_web_case_clipping_plane(index::Int)
    throw(ArgumentError("WebGLExportCase clipping plane $index must be finite"))
end

function _web_validate_case_clipping_planes(clipping_planes::AbstractVector{<:Plane})
    for (index, plane) in enumerate(clipping_planes)
        normal = plane.normal
        isfinite(normal.x) && isfinite(normal.y) && isfinite(normal.z) &&
            isfinite(plane.constant) || _throw_web_case_clipping_plane(index)
    end
    return nothing
end

function _web_case_clipping_planes(clipping_planes::AbstractVector{<:Plane})
    _web_validate_case_clipping_planes(clipping_planes)
    return [Plane(Vec3(Float64(plane.normal.x), Float64(plane.normal.y),
                       Float64(plane.normal.z)), Float64(plane.constant))
            for plane in clipping_planes]
end

@noinline _throw_web_camera_vector(kind::String, label::String) =
    throw(ArgumentError("WebGL export $kind $label must be finite"))

function _web_validate_camera_vectors(camera, kind::String)
    for (label, value) in (("position", camera.position),
                           ("target", camera.target), ("up", camera.up))
        isfinite(value.x) && isfinite(value.y) && isfinite(value.z) ||
            _throw_web_camera_vector(kind, label)
    end
    local_up = camera.up
    max(abs(local_up.x), abs(local_up.y), abs(local_up.z)) > 0.0 ||
        throw(ArgumentError("WebGL export $kind up must be non-zero"))
    position, target, up = _camera_world_pose(camera)
    for (label, value) in (("position", position),
                           ("target", target), ("up", up))
        isfinite(value.x) && isfinite(value.y) && isfinite(value.z) ||
            _throw_web_camera_vector(kind, label)
    end
    max(abs(up.x), abs(up.y), abs(up.z)) > 0.0 ||
        throw(ArgumentError("WebGL export $kind up must be non-zero"))
    return nothing
end

_web_validate_camera(::Nothing) = nothing

function _web_validate_camera(camera::PerspectiveCamera)
    _validated_perspective_params(camera.fov, camera.aspect, camera.near, camera.far)
    _validated_camera_zoom(camera.zoom)
    # The viewer rebuilds the off-axis frustum from the exported view window and
    # film offset; projection_matrix rejects one it cannot represent.
    (_camera_view_active(camera.view) || !iszero(camera.film_offset)) &&
        projection_matrix(camera)
    _web_validate_camera_vectors(camera, "PerspectiveCamera")
    return nothing
end

function _web_validate_camera(camera::OrthographicCamera)
    _validated_orthographic_params(camera.left, camera.right, camera.bottom,
                                   camera.top, camera.near, camera.far)
    _validated_camera_zoom(camera.zoom)
    _camera_view_active(camera.view) && projection_matrix(camera)
    _web_validate_camera_vectors(camera, "OrthographicCamera")
    return nothing
end

function _web_validate_camera(camera::ArrayCamera)
    length(camera.cameras) == length(camera.viewports) ||
        throw(ArgumentError("ArrayCamera cameras and viewports lengths must match"))
    for subcamera in camera.cameras
        _web_validate_camera(subcamera)
    end
    return nothing
end

_web_validate_camera(camera) =
    throw(ArgumentError("WebGLExportCase camera must be nothing, PerspectiveCamera, OrthographicCamera, or ArrayCamera"))

function WebGLExportCase(id::String, title::String, subtitle::String, scene::Scene;
                         target=Vec3(0.0, 0.0, 0.0), radius::Real=8.0,
                         height::Real=3.0, fov::Real=pi/4,
                         tone_mapping::Symbol=:none,
                         tone_exposure::Real=1.0,
                         output_color_space::Symbol=:srgb,
                         animations::AbstractVector{AnimationClip}=AnimationClip[],
                         clipping_planes::AbstractVector{<:Plane}=Plane{Float64}[],
                         camera=nothing)
    _web_tone_mapping_id(tone_mapping)
    _web_output_color_space_id(output_color_space)
    _web_validate_camera(camera)
    tone_exposure isa Bool &&
        throw(ArgumentError("tone_exposure must be finite and non-negative"))
    exposure = Float64(tone_exposure)
    (isfinite(exposure) && exposure >= 0.0) ||
        throw(ArgumentError("tone_exposure must be finite and non-negative"))
    WebGLExportCase(id, title, subtitle, scene, _web_case_vec3(target, "target"),
                    _web_case_positive(radius, "radius"),
                    _web_case_finite(height, "height"), _web_case_fov(fov),
                    tone_mapping, exposure,
                    output_color_space,
                    collect(AnimationClip, animations),
                    _web_case_clipping_planes(clipping_planes),
                    camera)
end

function _web_tone_mapping_id(tone_mapping::Symbol)
    tone_mapping === :none && return 0
    tone_mapping === :linear && return 1
    tone_mapping === :reinhard && return 2
    tone_mapping === :aces && return 3
    # three.js r186 CineonToneMapping, ACESFilmicToneMapping, AgXToneMapping and
    # NeutralToneMapping (tonemapping_pars_fragment.glsl.js); `:aces` stays the Narkowicz fit.
    tone_mapping === :cineon && return 4
    tone_mapping === :aces_filmic && return 5
    tone_mapping === :agx && return 6
    tone_mapping === :neutral && return 7
    throw(ArgumentError("unsupported WebGL export tone_mapping: $tone_mapping"))
end

function _web_output_color_space_id(output_color_space::Symbol)
    output_color_space === :linear && return 0
    output_color_space === :srgb && return 1
    throw(ArgumentError("unsupported WebGL export output_color_space: $output_color_space"))
end

function _validate_webgl_export_case(case::WebGLExportCase)
    _validated_scene_color(getfield(case.scene, :background), "Scene background")
    _validate_fog(case.scene.fog)
    _web_case_vec3(case.target, "target")
    _web_case_positive(case.radius, "radius")
    _web_case_finite(case.height, "height")
    _web_case_fov(case.fov)
    _web_tone_mapping_id(case.tone_mapping)
    isfinite(case.tone_exposure) && case.tone_exposure >= 0.0 ||
        throw(ArgumentError("tone_exposure must be finite and non-negative"))
    _web_output_color_space_id(case.output_color_space)
    _web_validate_case_clipping_planes(case.clipping_planes)
    _check_alpha_to_coverage_tree(case.scene, !isempty(case.clipping_planes))
    foreach(_web_check_alpha_to_coverage_tracks, case.animations)
    _web_validate_camera(case.camera)
    foreach(_require_web_exportable_clip, case.animations)
    foreach(_web_validate_pivot_tracks, case.animations)
    traverse(case.scene, o -> (o isa Union{LineObject,LineSegments,LineLoop,PointsObject} || (o isa InstancedMesh && !_instanced_triangle_drawable(o))) && o.cast_shadow && throw(ArgumentError("WebGL export does not support shadow-casting lines or points (cast_shadow=true); the CPU renderers draw them into shadow maps")))
    _web_has_shadow_light(case.scene) &&
        traverse(case.scene, o -> _visible_in_tree(o) &&
                                  _check_primitive_receive_shadow(o, "WebGL export"))
    return nothing
end

# Whether the viewer draws shadow maps for the scene: a light casts shadows.
# Walks the tree as `traverse` does, without a closure over a mutable flag
# (which allocated on every validation).
function _web_has_shadow_light(obj::AbstractObject3D)
    obj isa Union{DirectionalLight,SpotLight,PointLight} && obj.cast_shadow &&
        return true
    for child in get_children(obj)
        _web_has_shadow_light(child) && return true
    end
    return false
end

# Escape `<` to its \uXXXX form so no embedded user string can trip the HTML
# script-data tokenizer (`</script`, or the `<!--<script` double-escape entry)
# and break the surrounding <script> block. `<` is exactly `<` inside a JS
# string literal, so the decoded value is preserved. U+2028/U+2029 are line
# terminators inside string literals before ES2019, so they are escaped too.
function _js_write_str(io::IO, s::AbstractString)
    write(io, '"')
    for c in s
        if c == '\\'
            write(io, "\\\\")
        elseif c == '"'
            write(io, "\\\"")
        elseif c == '\b'
            write(io, "\\b")
        elseif c == '\f'
            write(io, "\\f")
        elseif c == '\n'
            write(io, "\\n")
        elseif c == '\r'
            write(io, "\\r")
        elseif c == '\t'
            write(io, "\\t")
        elseif c == '<'
            write(io, "\\u003c")
        elseif c == '\u2028'
            write(io, "\\u2028")
        elseif c == '\u2029'
            write(io, "\\u2029")
        elseif c < ' '
            # The HTML script-data tokenizer replaces a raw U+0000 with U+FFFD
            # before JavaScript sees it; escape every remaining C0 control.
            write(io, "\\u00")
            write(io, UInt8('0') + UInt8(c) >> 4)
            write(io, "0123456789abcdef"[(UInt8(c) & 0x0f) + 1])
        else
            isvalid(c) || throw(ArgumentError(
                "WebGL export strings must be valid Unicode; got $(repr(s))"))
            write(io, c)
        end
    end
    write(io, '"')
    return nothing
end

function _js_write_symbol(io::IO, s::Symbol)
    write(io, '"')
    print(io, s)
    write(io, '"')
    return nothing
end
function _js_str(s::AbstractString)
    io = IOBuffer()
    _js_write_str(io, s)
    return String(take!(io))
end
const _WEB_NUM_BUFFER_BYTES = 64
const _WEB_NUM_PRINTF_FORMAT = Printf.Format("%.17g")

_web_num_buffer() = Base.StringVector(_WEB_NUM_BUFFER_BYTES)

@inline function _js_write_int(io::IO, x::Int, buf::Vector{UInt8})
    # A signed 64-bit decimal needs at most 20 bytes.
    length(buf) < 21 && resize!(buf, 21)
    pos = 1
    if x < 0
        @inbounds buf[1] = UInt8('-')
        pos = 2
    end
    # Two's-complement magnitude; also exact for typemin(Int).
    v = x < 0 ? zero(UInt64) - (x % UInt64) : x % UInt64
    n = _web_write_decimal_digits!(buf, pos, v, ndigits(v)) - 1
    GC.@preserve buf unsafe_write(io, pointer(buf), UInt(n))
    return nothing
end

# Same text as `print(io, x)` for an Int, without allocating a String per call.
function _web_print_int(io::IO, x::Int)
    if x < 0
        write(io, UInt8('-'))
    end
    v = x < 0 ? zero(UInt64) - (x % UInt64) : x % UInt64
    scale = UInt64(1)
    while v ÷ scale >= UInt64(10)
        scale *= UInt64(10)
    end
    while true
        write(io, UInt8('0') + ((v ÷ scale) % UInt64(10)) % UInt8)
        scale == 1 && break
        scale ÷= UInt64(10)
    end
    return nothing
end

function _js_num(x::Real)
    io = IOBuffer(sizehint=32)
    _js_write_num(io, x)
    return String(take!(io))
end

# Exported numbers use Printf's "%.17g" text (round-trip exact). Printf derives
# the %g exponent from a 17-decimal `Ryu.writeexp` (18 significant digits) and
# then formats again with `writefixed`, so every number costs two Ryu passes.
# `_web_format_g17!` produces the same bytes for the fixed-notation range with
# exact integer arithmetic: a normal double is m * 2^e with m < 2^53, and for
# 1e-5 <= |x| < 1e17 every scaled product m * 10^p (p <= 22) fits in UInt128.
# Both roundings are round-half-even on the exact value, like Ryu's tie rule
# (base/ryu/exp.jl and fixed.jl: `roundUp == 2` rounds only odd digits).
# Values outside that range (exponent notation, subnormals) use Printf.
const _WEB_G17_POW10 = ntuple(i -> UInt128(10)^(i - 1), 23)  # 10^0 ... 10^22
const _WEB_G17_E17 = UInt64(10)^17
const _WEB_G17_E18 = UInt64(10)^18
# floor(k * log10(2)) estimates the decimal exponent of a value in [2^k, 2^(k+1)).
const _WEB_LOG10_2 = 0.30102999566398120

# Round-half-even of m * 2^e * 10^p; callers keep the result below 10^18.
@inline function _web_g17_scaled_round(m::UInt64, e::Int, p::Int)
    product = UInt128(m) * @inbounds(_WEB_G17_POW10[p + 1])
    e >= 0 && return (product << e) % UInt64
    shift = -e
    q = product >> shift
    r = product - (q << shift)
    half = UInt128(1) << (shift - 1)
    (r > half || (r == half && isodd(q))) && (q += one(UInt128))
    return q % UInt64
end

const _WEB_DIGIT_PAIRS = let pairs = Vector{UInt8}(undef, 200)
    for i in 0:99
        pairs[2i + 1] = UInt8('0') + UInt8(i ÷ 10)
        pairs[2i + 2] = UInt8('0') + UInt8(i % 10)
    end
    Tuple(pairs)
end

# Writes the lowest `ndig` decimal digits of `v` (zero-padded) at `pos`.
@inline function _web_write_decimal_digits!(buf::Vector{UInt8}, pos::Int, v::UInt64,
                                            ndig::Int)
    last = pos + ndig - 1
    p = last
    @inbounds while p > pos
        q = v ÷ UInt64(100)
        r = (v - q * UInt64(100)) % Int
        buf[p] = _WEB_DIGIT_PAIRS[2r + 2]
        buf[p - 1] = _WEB_DIGIT_PAIRS[2r + 1]
        v = q
        p -= 2
    end
    p == pos && @inbounds(buf[p] = UInt8('0') + (v % UInt64(10)) % UInt8)
    return last + 1
end

# Writes "%.17g" text of a finite `x` into `buf` (at least 64 bytes) and returns
# the byte count, or 0 when `x` is outside the exact fast range.
function _web_format_g17!(buf::Vector{UInt8}, x::Float64)
    if x == 0.0
        signbit(x) || (@inbounds buf[1] = UInt8('0'); return 1)
        @inbounds buf[1] = UInt8('-')
        @inbounds buf[2] = UInt8('0')
        return 2
    end
    ax = abs(x)
    (ax >= 1.0e-5 && ax < 1.0e17) || return 0
    bits = reinterpret(UInt64, ax)
    m = (bits & 0x000fffffffffffff) | 0x0010000000000000
    e = Int(bits >> 52) - 1075
    # The true decimal exponent is est or est + 1.
    est = floor(Int, (e + 52) * _WEB_LOG10_2)
    x0 = est + 1
    n18 = _web_g17_scaled_round(m, e, 17 - x0)
    if n18 < _WEB_G17_E17
        x0 = est
        n18 = _web_g17_scaled_round(m, e, 17 - x0)
    end
    # Printf's exponent is that of the value rounded to 18 significant digits.
    xexp = n18 >= _WEB_G17_E18 ? x0 + 1 : x0
    (-4 <= xexp < 17) || return 0
    decimals = 16 - xexp
    n = _web_g17_scaled_round(m, e, decimals)
    pos = 1
    if signbit(x)
        @inbounds buf[1] = UInt8('-')
        pos = 2
    end
    if decimals >= 18
        # n <= 10^17 < 10^decimals: no integer digits.
        ip = UInt64(0)
        fp = n
    else
        scale = @inbounds(_WEB_G17_POW10[decimals + 1]) % UInt64
        ip = n ÷ scale
        fp = n - ip * scale
    end
    pos = _web_write_decimal_digits!(buf, pos, ip, ndigits(ip))
    if fp != 0
        while fp % UInt64(10) == 0
            fp ÷= UInt64(10)
            decimals -= 1
        end
        @inbounds buf[pos] = UInt8('.')
        pos += 1
        pos = _web_write_decimal_digits!(buf, pos, fp, decimals)
    end
    return pos - 1
end

# Neither path allocates per number. Printf's buffer method needs no libc
# symbol lookup, and the 64-byte buffer fits its scientific-notation scratch.
@inline function _js_write_finite_num(io::IO, x::Float64, buf::Vector{UInt8})
    length(buf) < _WEB_NUM_BUFFER_BYTES && resize!(buf, _WEB_NUM_BUFFER_BYTES)
    n = _web_format_g17!(buf, x)
    n == 0 && (n = Printf.format(buf, 1, _WEB_NUM_PRINTF_FORMAT, x) - 1)
    GC.@preserve buf unsafe_write(io, pointer(buf), UInt(n))
    return nothing
end

@noinline _throw_web_nonfinite_number(x::Float64) =
    throw(ArgumentError("WebGL export cannot serialize the non-finite number $x"))

@inline function _js_write_num(io::IO, x::Real, buf::Vector{UInt8})
    xf = Float64(x)
    isfinite(xf) || _throw_web_nonfinite_number(xf)
    _js_write_finite_num(io, xf, buf)
    return nothing
end

# Integers within +-2^53 convert to Float64 exactly and have at most 16 digits,
# so their "%.17g" text is the plain decimal integer.
const _WEB_MAX_EXACT_INT = 2^53

@inline function _js_write_num(io::IO, x::Union{Int,Int32,UInt32,Int16,UInt16,Int8,UInt8},
                               buf::Vector{UInt8})
    if -_WEB_MAX_EXACT_INT <= x <= _WEB_MAX_EXACT_INT
        _js_write_int(io, Int(x), buf)
    else
        _js_write_finite_num(io, Float64(x), buf)
    end
    return nothing
end

function _js_write_num(io::IO, x::Real)
    return _js_write_num(io, x, _web_num_buffer())
end
const _WEB_JSON_ARRAY_SIZEHINT_LIMIT = 64 * 1024 * 1024

function _web_num_array_sizehint(n::Integer)
    n <= 0 && return 2
    limit = (_WEB_JSON_ARRAY_SIZEHINT_LIMIT - 2) ÷ 26
    capped = n > limit ? limit : Int(n)
    return 2 + 26 * capped
end

function _web_byte_array_sizehint(n::Integer)
    n <= 0 && return 2
    limit = (_WEB_JSON_ARRAY_SIZEHINT_LIMIT - 2) ÷ 4
    capped = n > limit ? limit : Int(n)
    return 2 + 4 * capped
end

@inline _web_sizehint_mul(a::Integer, b::Integer) =
    (a <= 0 || b <= 0) ? 0 :
    (a > typemax(Int) ÷ b ? typemax(Int) : Int(a) * Int(b))

@inline _web_sizehint_add(a::Integer, b::Integer) =
    a > typemax(Int) - b ? typemax(Int) : Int(a) + Int(b)

function _js_write_array(io::IO, xs, num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    for x in xs
        first ? (first = false) : write(io, ',')
        _js_write_num(io, x, num_buf)
    end
    write(io, ']')
    return nothing
end
function _js_write_array(io::IO, xs)
    return _js_write_array(io, xs, _web_num_buffer())
end
function _js_array(xs)
    io = IOBuffer(sizehint=_web_num_array_sizehint(length(xs)))
    _js_write_array(io, xs)
    return String(take!(io))
end
function _js_write_index_array_zero_based(io::IO, indices::AbstractVector{<:Integer},
                                          num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    for index in indices
        first ? (first = false) : write(io, ',')
        _js_write_num(io, index - 1, num_buf)
    end
    write(io, ']')
    return nothing
end
function _js_index_array_zero_based(indices::AbstractVector{<:Integer})
    io = IOBuffer(sizehint=_web_num_array_sizehint(length(indices)))
    _js_write_index_array_zero_based(io, indices, _web_num_buffer())
    return String(take!(io))
end
function _js_write_repeated_array(io::IO, value::Real, n::Integer,
                                  num_buf::Vector{UInt8})
    write(io, '[')
    for i in 1:n
        i == 1 || write(io, ',')
        _js_write_num(io, value, num_buf)
    end
    write(io, ']')
    return nothing
end
function _js_repeated_array(value::Real, n::Integer)
    lit = _js_num(value)
    io = IOBuffer()
    write(io, '[')
    for i in 1:n
        i == 1 || write(io, ',')
        write(io, lit)
    end
    write(io, ']')
    return String(take!(io))
end
function _js_repeated_pattern_array(pattern::NTuple{N,<:Real}, count::Integer) where {N}
    lits = ntuple(i -> _js_num(pattern[i]), Val(N))
    io = IOBuffer()
    write(io, '[')
    first = true
    for _ in 1:count
        for lit in lits
            first ? (first = false) : write(io, ',')
            write(io, lit)
        end
    end
    write(io, ']')
    return String(take!(io))
end
function _js_write_attribute_components_array(io::IO, data::AbstractVector, stride::Int,
                                              components::Int, n_items::Int,
                                              num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    @inbounds for i in 1:n_items
        base = (i - 1) * stride
        for j in 1:components
            first ? (first = false) : write(io, ',')
            _js_write_num(io, data[base + j], num_buf)
        end
    end
    write(io, ']')
    return nothing
end
function _js_write_attribute_components_array(io::IO, data::AbstractVector, stride::Int,
                                              components::Int, n_items::Int)
    return _js_write_attribute_components_array(io, data, stride, components, n_items,
                                                _web_num_buffer())
end
function _js_write_skin_indices_array(io::IO, indices::AbstractVector{<:NTuple{4,Int}},
                                      num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    @inbounds for idx in indices
        for k in 1:4
            first ? (first = false) : write(io, ',')
            _js_write_num(io, idx[k] - 1, num_buf)
        end
    end
    write(io, ']')
    return nothing
end
function _js_skin_indices_array(indices::AbstractVector{<:NTuple{4,Int}})
    io = IOBuffer(sizehint=_web_num_array_sizehint(4 * length(indices)))
    _js_write_skin_indices_array(io, indices, _web_num_buffer())
    return String(take!(io))
end
function _js_write_skin_weights_array(io::IO,
                                      weights::AbstractVector{<:NTuple{4,Float64}},
                                      num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    @inbounds for w in weights
        for k in 1:4
            first ? (first = false) : write(io, ',')
            _js_write_num(io, w[k], num_buf)
        end
    end
    write(io, ']')
    return nothing
end
function _js_skin_weights_array(weights::AbstractVector{<:NTuple{4,Float64}})
    io = IOBuffer(sizehint=_web_num_array_sizehint(4 * length(weights)))
    _js_write_skin_weights_array(io, weights, _web_num_buffer())
    return String(take!(io))
end
function _web_nested_num_array_sizehint(n_items::Integer, components::Integer)
    (n_items <= 0 || components <= 0) && return 2
    n_nums = (n_items > typemax(Int) || components > typemax(Int) ||
              n_items > typemax(Int) ÷ components) ? typemax(Int) : Int(n_items) * Int(components)
    item_limit = _WEB_JSON_ARRAY_SIZEHINT_LIMIT ÷ 3
    capped_items = n_items > item_limit ? item_limit : Int(n_items)
    base = _web_num_array_sizehint(n_nums)
    extra = 3 * capped_items
    return min(_WEB_JSON_ARRAY_SIZEHINT_LIMIT, base + extra)
end
function _js_write_vec(io::IO, v::Vec2, num_buf::Vector{UInt8})
    write(io, '[')
    _js_write_num(io, v.x, num_buf)
    write(io, ',')
    _js_write_num(io, v.y, num_buf)
    write(io, ']')
    return nothing
end
function _js_write_vec(io::IO, v::Vec3, num_buf::Vector{UInt8})
    write(io, '[')
    _js_write_num(io, v.x, num_buf)
    write(io, ',')
    _js_write_num(io, v.y, num_buf)
    write(io, ',')
    _js_write_num(io, v.z, num_buf)
    write(io, ']')
    return nothing
end
function _js_write_quat(io::IO, q::Quaternion, num_buf::Vector{UInt8})
    write(io, '[')
    _js_write_num(io, q.x, num_buf)
    write(io, ',')
    _js_write_num(io, q.y, num_buf)
    write(io, ',')
    _js_write_num(io, q.z, num_buf)
    write(io, ',')
    _js_write_num(io, q.w, num_buf)
    write(io, ']')
    return nothing
end
function _js_write_color(io::IO, c::Color3, num_buf::Vector{UInt8})
    write(io, '[')
    _js_write_num(io, c.r, num_buf)
    write(io, ',')
    _js_write_num(io, c.g, num_buf)
    write(io, ',')
    _js_write_num(io, c.b, num_buf)
    write(io, ']')
    return nothing
end
function _js_write_mat(io::IO, m::Mat4, num_buf::Vector{UInt8})
    return _js_write_array(io, m.e, num_buf)
end
function _js_write_plane(io::IO, p::Plane, num_buf::Vector{UInt8})
    write(io, '[')
    _js_write_num(io, p.normal.x, num_buf)
    write(io, ',')
    _js_write_num(io, p.normal.y, num_buf)
    write(io, ',')
    _js_write_num(io, p.normal.z, num_buf)
    write(io, ',')
    _js_write_num(io, p.constant, num_buf)
    write(io, ']')
    return nothing
end
function _js_color(c::Color3)
    io = IOBuffer(sizehint=_web_nested_num_array_sizehint(1, 3))
    _js_write_color(io, c, _web_num_buffer())
    return String(take!(io))
end
function _js_color_array(colors::AbstractVector{<:Color3})
    io = IOBuffer(sizehint=_web_nested_num_array_sizehint(length(colors), 3))
    write(io, '[')
    first = true
    num_buf = _web_num_buffer()
    for color in colors
        first ? (first = false) : write(io, ',')
        _js_write_color(io, color, num_buf)
    end
    write(io, ']')
    return String(take!(io))
end
function _js_mat(m::Mat4)
    io = IOBuffer(sizehint=_web_num_array_sizehint(16))
    _js_write_mat(io, m, _web_num_buffer())
    return String(take!(io))
end
function _js_mat_array(ms::AbstractVector{<:Mat4})
    io = IOBuffer(sizehint=_web_nested_num_array_sizehint(length(ms), 16))
    write(io, '[')
    first = true
    num_buf = _web_num_buffer()
    for m in ms
        first ? (first = false) : write(io, ',')
        _js_write_mat(io, m, num_buf)
    end
    write(io, ']')
    return String(take!(io))
end
_html_escape(s::AbstractString) = replace(s, "&"=>"&amp;", "<"=>"&lt;", ">"=>"&gt;", "\""=>"&quot;")

# The page title is RCDATA. The HTML tokenizer replaces U+0000 there with U+FFFD
# (unexpected-null-character), and a character reference `&#0;` is replaced the same way
# (null-character-reference), so no markup can carry it; invalid UTF-8 is decoded to
# U+FFFD as well. Either would silently publish a different title, so both are rejected.
function _web_validate_title(title::AbstractString)
    isvalid(title) ||
        throw(ArgumentError("save_webgl_html title must be valid Unicode; got $(repr(title))"))
    occursin('\0', title) &&
        throw(ArgumentError("save_webgl_html title cannot contain U+0000, which HTML replaces with U+FFFD"))
    return nothing
end
# Component-wise color product (three.js InstancedMesh per-instance color
# multiplies the material color).
_web_color_mul(a::Color3, b::Color3) = Color3(a.r * b.r, a.g * b.g, a.b * b.b)

function _web_material_color(mat)
    if hasproperty(mat, :color)
        return _validated_material_color(getproperty(mat, :color), :color)
    elseif mat isa MeshNormalMaterial
        return Color3(0.62, 0.86, 1.0)
    else
        return Color3(1.0, 1.0, 1.0)
    end
end

_web_material_size(mat) = hasproperty(mat, :size) ?
    _point_material_size(getproperty(mat, :size)) : 1.0
function _web_material_linewidth(mat)
    return hasproperty(mat, :linewidth) ?
        _line_material_width(getproperty(mat, :linewidth)) : 1.0
end
_web_material_line_dashed(mat) = mat isa LineDashedMaterial
_web_material_dash_size(mat) = mat isa LineDashedMaterial ? mat.dash_size : 1.0
_web_material_gap_size(mat) = mat isa LineDashedMaterial ? mat.gap_size : 0.0
_web_material_dash_scale(mat) = mat isa LineDashedMaterial ? mat.scale : 1.0
_web_material_opacity(mat) = hasproperty(mat, :opacity) ?
    _validated_material_opacity(getproperty(mat, :opacity)) : 1.0
_web_material_alpha_test(mat) =
    hasproperty(mat, :alpha_test) ?
    _validated_material_alpha_test(getproperty(mat, :alpha_test)) : 0.0
_web_material_alpha_texture(mat) =
    hasproperty(mat, :alpha_map) && getproperty(mat, :alpha_map) isa Texture ? getproperty(mat, :alpha_map) : nothing
_web_material_emissive_texture(mat) =
    hasproperty(mat, :emissive_map) && getproperty(mat, :emissive_map) isa Texture ? getproperty(mat, :emissive_map) : nothing
_web_material_ao_texture(mat) =
    hasproperty(mat, :ao_map) && getproperty(mat, :ao_map) isa Texture ? getproperty(mat, :ao_map) : nothing
_web_material_light_texture(mat) =
    hasproperty(mat, :light_map) && getproperty(mat, :light_map) isa Texture ? getproperty(mat, :light_map) : nothing
_web_material_roughness_texture(mat) =
    hasproperty(mat, :roughness_map) && getproperty(mat, :roughness_map) isa Texture ? getproperty(mat, :roughness_map) : nothing
_web_material_metalness_texture(mat) =
    hasproperty(mat, :metalness_map) && getproperty(mat, :metalness_map) isa Texture ? getproperty(mat, :metalness_map) : nothing
_web_material_normal_texture(mat) =
    hasproperty(mat, :normal_map) && getproperty(mat, :normal_map) isa Texture ? getproperty(mat, :normal_map) : nothing
# A normal scale is written as one number when its axes agree and as [x, y] otherwise;
# `_WEB_NORMAL_SCALE_XY_REWRITES` makes the viewer's uniforms vec2 for the latter.
_web_normal_scale_value(scale) = scale
_web_normal_scale_value(scale::Vec2) = scale.x == scale.y ? scale.x : scale
_js_write_normal_scale(io::IO, scale::Real, num_buf::Vector{UInt8}) =
    _js_write_num(io, scale, num_buf)
function _js_write_normal_scale(io::IO, scale::Vec2, num_buf::Vector{UInt8})
    write(io, '[')
    _js_write_num(io, scale.x, num_buf)
    write(io, ',')
    _js_write_num(io, scale.y, num_buf)
    write(io, ']')
    return nothing
end
# A bump map is only active without a normal map (`_material_bump_active`), so the viewer
# samples it through the normal-map slot; `bumpScale` in the JSON selects bump shading.
_web_material_normal_slot_texture(mat) =
    _material_bump_active(mat) ? _material_bump_map(mat) : _web_material_normal_texture(mat)
_web_material_normal_scale(mat) =
    hasproperty(mat, :normal_scale) ?
    _web_normal_scale_value(
        _validated_material_normal_scale(getproperty(mat, :normal_scale))) : 1.0
_web_material_matcap_texture(mat) =
    hasproperty(mat, :matcap) && getproperty(mat, :matcap) isa Texture ? getproperty(mat, :matcap) : nothing
_web_material_gradient_texture(mat) =
    hasproperty(mat, :gradient_map) && getproperty(mat, :gradient_map) isa Texture ? getproperty(mat, :gradient_map) : nothing
_web_material_clearcoat_texture(mat) =
    hasproperty(mat, :clearcoat_map) && getproperty(mat, :clearcoat_map) isa Texture ? getproperty(mat, :clearcoat_map) : nothing
_web_material_clearcoat_roughness_texture(mat) =
    hasproperty(mat, :clearcoat_roughness_map) && getproperty(mat, :clearcoat_roughness_map) isa Texture ? getproperty(mat, :clearcoat_roughness_map) : nothing
_web_material_clearcoat_normal_texture(mat) =
    hasproperty(mat, :clearcoat_normal_map) && getproperty(mat, :clearcoat_normal_map) isa Texture ? getproperty(mat, :clearcoat_normal_map) : nothing
_web_material_clearcoat_normal_scale(mat) =
    hasproperty(mat, :clearcoat_normal_scale) ?
    _web_normal_scale_value(
        _validated_material_clearcoat_normal_scale(
            getproperty(mat, :clearcoat_normal_scale))) : 1.0
_web_material_transmission_texture(mat) =
    hasproperty(mat, :transmission_map) && getproperty(mat, :transmission_map) isa Texture ? getproperty(mat, :transmission_map) : nothing
_web_material_thickness_texture(mat) =
    hasproperty(mat, :thickness_map) && getproperty(mat, :thickness_map) isa Texture ? getproperty(mat, :thickness_map) : nothing
_web_material_sheen_color_texture(mat) =
    hasproperty(mat, :sheen_color_map) && getproperty(mat, :sheen_color_map) isa Texture ? getproperty(mat, :sheen_color_map) : nothing
_web_material_sheen_roughness_texture(mat) =
    hasproperty(mat, :sheen_roughness_map) && getproperty(mat, :sheen_roughness_map) isa Texture ? getproperty(mat, :sheen_roughness_map) : nothing
_web_material_iridescence_texture(mat) =
    hasproperty(mat, :iridescence_map) && getproperty(mat, :iridescence_map) isa Texture ? getproperty(mat, :iridescence_map) : nothing
_web_material_iridescence_thickness_texture(mat) =
    hasproperty(mat, :iridescence_thickness_map) && getproperty(mat, :iridescence_thickness_map) isa Texture ? getproperty(mat, :iridescence_thickness_map) : nothing
_web_material_specular_intensity_texture(mat) =
    hasproperty(mat, :specular_intensity_map) && getproperty(mat, :specular_intensity_map) isa Texture ? getproperty(mat, :specular_intensity_map) : nothing
_web_material_specular_color_texture(mat) =
    hasproperty(mat, :specular_color_map) && getproperty(mat, :specular_color_map) isa Texture ? getproperty(mat, :specular_color_map) :
    hasproperty(mat, :specular_map) && getproperty(mat, :specular_map) isa Texture ? getproperty(mat, :specular_map) : nothing
_web_material_glossiness_texture(mat) =
    hasproperty(mat, :glossiness_map) && getproperty(mat, :glossiness_map) isa Texture ? getproperty(mat, :glossiness_map) : nothing
_web_material_glossiness_packed(mat) =
    _web_material_glossiness_texture(mat) !== nothing &&
    _web_material_glossiness_texture(mat) === _web_material_specular_color_texture(mat)
_web_material_anisotropy_texture(mat) =
    hasproperty(mat, :anisotropy_map) && getproperty(mat, :anisotropy_map) isa Texture ? getproperty(mat, :anisotropy_map) : nothing
function _web_material_env_texture(mat)
    hasproperty(mat, :envmap) || return nothing
    env = getproperty(mat, :envmap)
    env isa CubeTexture && return env
    # A rotated scene environment (`_prepare_scene_environment!`).
    env isa _RotatedEnvironmentMap && return env.cube
    return nothing
end
# A Lambert/Phong scene environment (`_SceneIrradiance`) and its PMREM atlas.
function _web_material_irradiance(mat)
    hasproperty(mat, :envmap) || return nothing
    env = getproperty(mat, :envmap)
    return env isa _SceneIrradiance ? env : nothing
end
function _web_material_irradiance_texture(mat)
    irradiance = _web_material_irradiance(mat)
    return irradiance === nothing ? nothing : _cube_uv_texture(irradiance.map)
end
function _web_material_clipping_planes(mat)
    hasproperty(mat, :clipping_planes) || return _NO_PLANES
    planes = getproperty(mat, :clipping_planes)
    _validate_material_clipping_planes(planes)
    return planes
end
_web_material_emissive_color(mat) =
    hasproperty(mat, :emissive) ?
    _validated_material_color(getproperty(mat, :emissive), :emissive) :
    Color3(0.0, 0.0, 0.0)
_web_material_emissive_intensity(mat) =
    hasproperty(mat, :emissive_intensity) ?
    _validated_material_emissive_intensity(
        getproperty(mat, :emissive_intensity)) : 1.0
_web_material_ao_intensity(mat) =
    hasproperty(mat, :ao_map_intensity) ?
    _validated_material_ao_map_intensity(
        getproperty(mat, :ao_map_intensity)) : 1.0
_web_material_light_intensity(mat) =
    hasproperty(mat, :light_map_intensity) ?
    _validated_material_light_map_intensity(
        getproperty(mat, :light_map_intensity)) : 1.0
_web_material_roughness(mat) =
    hasproperty(mat, :roughness) ?
    _validated_material_roughness(getproperty(mat, :roughness)) : 0.65
_web_material_metalness(mat) =
    hasproperty(mat, :metalness) ?
    _validated_material_metalness(getproperty(mat, :metalness)) : 0.0
# MeshBasic/Lambert/Phong envmap combine (envmap_fragment.glsl.js): 0 without a
# classic environment map, else 1 multiply, 2 mix, 3 add.
_web_material_env_combine(mat) = 0
_web_material_env_combine(mat::_ClassicEnvMaterial) =
    mat.envmap isa CubeTexture ?
        (mat.combine === :multiply ? 1 : mat.combine === :mix ? 2 : 3) : 0
_web_material_env_intensity(mat) =
    hasproperty(mat, :env_map_intensity) ?
    _validated_material_env_map_intensity(
        getproperty(mat, :env_map_intensity)) : 1.0
_web_material_clearcoat(mat) =
    hasproperty(mat, :clearcoat) ?
    _validated_material_unit_interval(getproperty(mat, :clearcoat), :clearcoat) : 0.0
_web_material_clearcoat_roughness(mat) =
    hasproperty(mat, :clearcoat_roughness) ?
    _validated_material_unit_interval(getproperty(mat, :clearcoat_roughness),
                                      :clearcoat_roughness) : 0.0
_web_material_transmission(mat) =
    hasproperty(mat, :transmission) ?
    _validated_material_unit_interval(getproperty(mat, :transmission), :transmission) : 0.0
_web_material_thickness(mat) =
    hasproperty(mat, :thickness) ?
    _validated_material_nonnegative(getproperty(mat, :thickness), :thickness) : 0.0
_web_material_attenuation_distance(mat) =
    hasproperty(mat, :attenuation_distance) ?
    _validated_material_nonnegative(getproperty(mat, :attenuation_distance),
                                    :attenuation_distance) : 0.0
_web_material_attenuation_color(mat) =
    hasproperty(mat, :attenuation_color) ?
    _validated_material_color(getproperty(mat, :attenuation_color),
                              :attenuation_color) :
    Color3(1.0, 1.0, 1.0)
_web_material_ior(mat) =
    hasproperty(mat, :ior) ?
    _validated_material_at_least_one(getproperty(mat, :ior), :ior) : 1.5
_web_material_sheen(mat) =
    hasproperty(mat, :sheen) ?
    _validated_material_unit_interval(getproperty(mat, :sheen), :sheen) : 0.0
_web_material_sheen_color(mat) =
    hasproperty(mat, :sheen_color) ?
    _validated_material_color(getproperty(mat, :sheen_color), :sheen_color) :
    Color3(1.0, 1.0, 1.0)
_web_material_sheen_roughness(mat) =
    hasproperty(mat, :sheen_roughness) ?
    _validated_material_unit_interval(getproperty(mat, :sheen_roughness),
                                      :sheen_roughness) : 1.0
_web_material_iridescence(mat) =
    hasproperty(mat, :iridescence) ?
    _validated_material_unit_interval(getproperty(mat, :iridescence), :iridescence) : 0.0
_web_material_iridescence_ior(mat) =
    hasproperty(mat, :iridescence_ior) ?
    _validated_material_at_least_one(getproperty(mat, :iridescence_ior),
                                     :iridescence_ior) : 1.3
_web_material_iridescence_thickness_min(mat) =
    hasproperty(mat, :iridescence_thickness_min) ?
    _validated_material_nonnegative(getproperty(mat, :iridescence_thickness_min),
                                    :iridescence_thickness_min) : 0.0
_web_material_iridescence_thickness(mat) =
    hasproperty(mat, :iridescence_thickness) ?
    _validated_material_nonnegative(getproperty(mat, :iridescence_thickness),
                                    :iridescence_thickness) : 400.0
_web_material_specular_intensity(mat) =
    hasproperty(mat, :specular_intensity) ?
    _validated_material_unit_interval(getproperty(mat, :specular_intensity),
                                      :specular_intensity) : 1.0
function _web_material_specular_color(mat)
    if hasproperty(mat, :specular_color)
        return _validated_material_color(getproperty(mat, :specular_color),
                                         :specular_color)
    elseif hasproperty(mat, :specular)
        return _validated_material_color(getproperty(mat, :specular), :specular)
    end
    return Color3(1.0, 1.0, 1.0)
end
_web_material_anisotropy(mat) =
    hasproperty(mat, :anisotropy) ?
    _validated_material_unit_interval(getproperty(mat, :anisotropy), :anisotropy) : 0.0
_web_material_anisotropy_rotation(mat) =
    hasproperty(mat, :anisotropy_rotation) ?
    _validated_material_finite(getproperty(mat, :anisotropy_rotation),
                               :anisotropy_rotation) : 0.0
_web_material_dispersion(mat) =
    hasproperty(mat, :dispersion) ?
    _validated_material_nonnegative(getproperty(mat, :dispersion), :dispersion) : 0.0
_web_material_shininess(mat) =
    hasproperty(mat, :shininess) ?
    max(_validated_material_shininess(getproperty(mat, :shininess)),
        _PHONG_SHININESS_FLOOR) : 32.0
_web_material_glossiness(mat) =
    hasproperty(mat, :glossiness) ?
    _validated_material_unit_interval(getproperty(mat, :glossiness), :glossiness) :
    _phong_glossiness_from_shininess(_web_material_shininess(mat))

function _web_texture_average_color(tex::Texture)
    H, W, C = size(tex.data)
    (H > 0 && W > 0 && C > 0) || return Color3(0.0, 0.0, 0.0)
    n = Float64(H * W)
    channel_average(ch) = begin
        s = 0.0
        @inbounds for y in 1:H, x in 1:W
            v = tex.data[y, x, ch]
            s += isfinite(v) ? clamp(v, 0.0, 1.0) : 0.0
        end
        s / n
    end
    r = channel_average(1)
    # One- and two-channel data is luminance (+ alpha), as in `_texel` and the
    # uploaded RGBA bytes; channel 2 of a two-channel texture is alpha.
    g = C >= 3 ? channel_average(2) : r
    b = C >= 3 ? channel_average(3) : r
    return Color3(clamp(r, 0.0, 1.0), clamp(g, 0.0, 1.0), clamp(b, 0.0, 1.0))
end

function _web_write_env_json(io::IO, env, num_buf::Vector{UInt8})
    if !(env isa CubeTexture)
        write(io, "null")
        return nothing
    end
    write(io, "{\"colors\":[")
    for (i, face) in enumerate(env.faces)
        i == 1 || write(io, ',')
        _js_write_color(io, _web_texture_average_color(face), num_buf)
    end
    write(io, "],\"faces\":[")
    for (i, face) in enumerate(env.faces)
        i == 1 || write(io, ',')
        _web_write_cube_face_json(io, face, num_buf)
    end
    write(io, "]}")
    return nothing
end

function _web_write_env_json(io::IO, env)
    return _web_write_env_json(io, env, _web_num_buffer())
end

function _web_env_json(env)
    env isa CubeTexture || return "null"
    io = IOBuffer(sizehint=_web_env_json_sizehint(env))
    _web_write_env_json(io, env, _web_num_buffer())
    return String(take!(io))
end

function _web_fog_json(fog)
    fog === nothing && return "null"
    if fog isa Fog
        _validate_fog(fog)
        return "{\"type\":\"linear\",\"color\":" * _js_color(fog.color) *
               ",\"near\":" * _js_num(fog.near) *
               ",\"far\":" * _js_num(fog.far) * "}"
    elseif fog isa FogExp2
        _validate_fog(fog)
        return "{\"type\":\"exp2\",\"color\":" * _js_color(fog.color) *
               ",\"density\":" * _js_num(fog.density) * "}"
    end
    return "null"
end

function _web_camera_json_sizehint(camera)
    camera === nothing && return 4
    if camera isa PerspectiveCamera || camera isa OrthographicCamera
        return 512 + length(camera.name)
    elseif camera isa ArrayCamera
        sizehint = 64
        for cam in camera.cameras
            sizehint = _web_sizehint_add(sizehint, _web_camera_json_sizehint(cam))
        end
        for viewport in camera.viewports
            sizehint = _web_sizehint_add(sizehint, _web_num_array_sizehint(length(viewport)))
        end
        return sizehint
    end
    return 256
end

function _web_write_layer_mask(io::IO, object::AbstractObject3D, num_buf::Vector{UInt8})
    write(io, ",\"layerMask\":")
    _js_write_num(io, Float64(_object_layer_mask(object)), num_buf)
    return nothing
end

# three.js groupOrder and renderOrder (WebGLRenderLists.js:1-51), written only
# when non-zero; the viewer reads a missing value as 0. JSON has no infinity,
# and 1e999 parses to one.
function _web_write_render_order(io::IO, object::AbstractObject3D, num_buf::Vector{UInt8})
    group, order = _render_order_key(object)
    for (label, value) in ((",\"groupOrder\":", group), (",\"renderOrder\":", order))
        iszero(value) && continue
        write(io, label)
        isinf(value) ? write(io, value > 0 ? "1e999" : "-1e999") :
                       _js_write_num(io, value, num_buf)
    end
    return nothing
end

# An enabled set_view_offset! window as [full_width, full_height, x, y, width, height];
# nothing is written without one, so cameras without offsets export as before.
function _web_write_camera_view_offset(io::IO, view, num_buf::Vector{UInt8})
    _camera_view_active(view) || return nothing
    write(io, ",\"viewOffset\":[")
    for (i, value) in enumerate((view.full_width, view.full_height, view.offset_x,
                                 view.offset_y, view.width, view.height))
        i == 1 || write(io, ',')
        _js_write_num(io, value, num_buf)
    end
    write(io, ']')
    return nothing
end

function _web_write_camera_pose_fields(io::IO, camera, num_buf::Vector{UInt8})
    write(io, ",\"localTarget\":")
    _js_write_vec(io, camera.target, num_buf)
    write(io, ",\"localUp\":")
    _js_write_vec(io, camera.up, num_buf)
    write(io, ",\"rotationDriven\":", camera.rotation_driven ? "true" : "false")
    write(io, ",\"ignoreParentScale\":", camera.ignore_parent_scale ? "true" : "false")
    return nothing
end

function _web_write_camera_json_validated(io::IO, camera, num_buf::Vector{UInt8})
    if camera === nothing
        write(io, "null")
        return nothing
    end
    if camera isa PerspectiveCamera
        position, target, up = _camera_world_pose(camera)
        write(io, "{\"type\":\"perspective\",\"id\":")
        _web_print_int(io, camera.id)
        write(io, ",\"name\":")
        _js_write_str(io, camera.name)
        write(io, ",\"position\":")
        _js_write_vec(io, position, num_buf)
        write(io, ",\"target\":")
        _js_write_vec(io, target, num_buf)
        write(io, ",\"up\":")
        _js_write_vec(io, up, num_buf)
        write(io, ",\"fov\":")
        _js_write_num(io, camera.fov, num_buf)
        write(io, ",\"aspect\":")
        _js_write_num(io, camera.aspect, num_buf)
        write(io, ",\"near\":")
        _js_write_num(io, camera.near, num_buf)
        # _js_write_num rejects non-finite numbers; an infinite far clip plane
        # (CPU-supported) is written as the JS literal Infinity.
        write(io, ",\"far\":")
        if camera.far == Inf
            write(io, "Infinity")
        else
            _js_write_num(io, camera.far, num_buf)
        end
        write(io, ",\"zoom\":")
        _js_write_num(io, camera.zoom, num_buf)
        _web_write_camera_view_offset(io, camera.view, num_buf)
        if !iszero(camera.film_offset)
            write(io, ",\"filmOffset\":")
            _js_write_num(io, camera.film_offset, num_buf)
            write(io, ",\"filmGauge\":")
            _js_write_num(io, camera.film_gauge, num_buf)
        end
        _web_write_layer_mask(io, camera, num_buf)
        _web_write_camera_pose_fields(io, camera, num_buf)
        write(io, '}')
        return nothing
    elseif camera isa OrthographicCamera
        position, target, up = _camera_world_pose(camera)
        write(io, "{\"type\":\"orthographic\",\"id\":")
        _web_print_int(io, camera.id)
        write(io, ",\"name\":")
        _js_write_str(io, camera.name)
        write(io, ",\"position\":")
        _js_write_vec(io, position, num_buf)
        write(io, ",\"target\":")
        _js_write_vec(io, target, num_buf)
        write(io, ",\"up\":")
        _js_write_vec(io, up, num_buf)
        write(io, ",\"left\":")
        _js_write_num(io, camera.left, num_buf)
        write(io, ",\"right\":")
        _js_write_num(io, camera.right, num_buf)
        write(io, ",\"bottom\":")
        _js_write_num(io, camera.bottom, num_buf)
        write(io, ",\"top\":")
        _js_write_num(io, camera.top, num_buf)
        write(io, ",\"near\":")
        _js_write_num(io, camera.near, num_buf)
        write(io, ",\"far\":")
        _js_write_num(io, camera.far, num_buf)
        write(io, ",\"zoom\":")
        _js_write_num(io, camera.zoom, num_buf)
        _web_write_camera_view_offset(io, camera.view, num_buf)
        _web_write_layer_mask(io, camera, num_buf)
        _web_write_camera_pose_fields(io, camera, num_buf)
        write(io, '}')
        return nothing
    elseif camera isa ArrayCamera
        length(camera.cameras) == length(camera.viewports) ||
            throw(ArgumentError("ArrayCamera cameras and viewports lengths must match"))
        write(io, "{\"type\":\"array\",\"cameras\":[")
        for (i, cam) in enumerate(camera.cameras)
            i == 1 || write(io, ',')
            _web_write_camera_json_validated(io, cam, num_buf)
        end
        write(io, "],\"viewports\":[")
        for (i, viewport) in enumerate(camera.viewports)
            i == 1 || write(io, ',')
            _js_write_array(io, viewport, num_buf)
        end
        write(io, "]}")
        return nothing
    end
    throw(ArgumentError("unsupported WebGL export camera type: $(typeof(camera))"))
end

function _web_write_camera_json(io::IO, camera, num_buf::Vector{UInt8})
    _web_validate_camera(camera)
    return _web_write_camera_json_validated(io, camera, num_buf)
end

function _web_write_camera_json(io::IO, camera)
    return _web_write_camera_json(io, camera, _web_num_buffer())
end

function _web_camera_json(camera)
    _web_validate_camera(camera)
    io = IOBuffer(sizehint=_web_camera_json_sizehint(camera))
    _web_write_camera_json_validated(io, camera, _web_num_buffer())
    return String(take!(io))
end

# three.js treats `transparent` as authoritative: an opaque material with opacity below one is
# still drawn opaque (WebGLRenderLists.js push:134, WebGLState.js setMaterial:765).
# Line materials have no `transparent` field; there the CPU renderer blends when
# opacity is below one (`_primitive_transparent`), and the export follows it.
_web_material_transparent(mat) =
    _material_forces_blending(mat) ||
    (hasproperty(mat, :transparent) ? Bool(getproperty(mat, :transparent)) :
     _web_material_opacity(mat) < 1.0)

# WebGL enums for MaterialBlending (WebGLState.js equationToGL/factorToGL).
const _WEB_BLEND_EQUATIONS = Dict(:add => 0x8006, :subtract => 0x800A,
                                  :reverse_subtract => 0x800B,
                                  :min => 0x8007, :max => 0x8008)
const _WEB_BLEND_FACTORS = Dict(:zero => 0, :one => 1, :src_color => 0x0300,
                                :one_minus_src_color => 0x0301, :src_alpha => 0x0302,
                                :one_minus_src_alpha => 0x0303, :dst_alpha => 0x0304,
                                :one_minus_dst_alpha => 0x0305, :dst_color => 0x0306,
                                :one_minus_dst_color => 0x0307,
                                :src_alpha_saturate => 0x0308,
                                :constant_color => 0x8001,
                                :one_minus_constant_color => 0x8002,
                                :constant_alpha => 0x8003,
                                :one_minus_constant_alpha => 0x8004)

# The colour equation and factors a blended draw installs, resolved the way
# WebGLState.setBlending does (:644-694, :716-731). The viewer keeps the
# destination alpha at one (alpha factors ZERO/ONE), matching the CPU targets,
# which have no alpha channel.
function _web_blend_function(blending::MaterialBlending)
    mode = blending.mode
    premultiplied = blending.premultiplied_alpha
    mode === :normal && return (:add, premultiplied ? :one : :src_alpha, :one_minus_src_alpha)
    mode === :additive && return (:add, premultiplied ? :one : :src_alpha, :one)
    mode === :subtractive && return (:add, :zero, :one_minus_src_color)
    mode === :multiply && return (:add, :dst_color, :one_minus_src_alpha)
    mode === :custom && return (blending.equation, blending.src, blending.dst)
    throw(ArgumentError("blending :$mode has no blend function"))
end

@inline _web_blending_is_default(blending::MaterialBlending) =
    blending.mode === :normal && !blending.premultiplied_alpha

# Written only for a non-default blend; the viewer reads a missing
# `premultiplyColor` as false and a missing `blend` as NormalBlending, so
# exports without blend settings keep the 2.1 data byte for byte.
function _web_write_blending(io::IO, mat, premultiply_shader::Bool, num_buf)
    blending = material_blending(mat)
    _web_blending_is_default(blending) && return nothing
    if blending.premultiplied_alpha && premultiply_shader
        write(io, ",\"premultiplyColor\":true")
    end
    write(io, ",\"blend\":")
    if blending.mode === :none
        write(io, "{\"off\":true}")
        return nothing
    end
    equation, src, dst = _web_blend_function(blending)
    # WebGL 1 accepts SRC_ALPHA_SATURATE only as a source factor (WebGL 1.0
    # section 6.13, OpenGL ES 2.0 section 4.1.6); three.js renders with WebGL 2.
    dst === :src_alpha_saturate && throw(ArgumentError(
        "WebGL export cannot use :src_alpha_saturate as blend_dst; WebGL 1 accepts it only as blend_src"))
    write(io, "{\"equation\":")
    _web_print_int(io, Int(_WEB_BLEND_EQUATIONS[equation]))
    write(io, ",\"src\":")
    _web_print_int(io, Int(_WEB_BLEND_FACTORS[src]))
    write(io, ",\"dst\":")
    _web_print_int(io, Int(_WEB_BLEND_FACTORS[dst]))
    write(io, ",\"color\":[")
    c = blending.color
    for (i, value) in enumerate((c.r, c.g, c.b, blending.alpha))
        i == 1 || write(io, ',')
        _js_write_num(io, clamp(value, 0.0, 1.0), num_buf)
    end
    write(io, "]}")
    return nothing
end
_web_material_side(mat) = hasproperty(mat, :side) ?
    String(_validated_material_side(getproperty(mat, :side))) : "front"
_web_material_depth_test(mat) =
    hasproperty(mat, :depth_test) ? Bool(getproperty(mat, :depth_test)) : true
_web_material_depth_write(mat) =
    hasproperty(mat, :depth_write) ? Bool(getproperty(mat, :depth_write)) : true
function _web_material_depth_near(mat)
    mat isa MeshDistanceMaterial && return mat.near_distance
    mat isa MeshDepthMaterial || return 0.1
    near, _ = _validated_depth_material_params(mat.near, mat.far)
    return near
end
function _web_material_depth_far(mat)
    mat isa MeshDistanceMaterial && return mat.far_distance
    mat isa MeshDepthMaterial || return 100.0
    _, far = _validated_depth_material_params(mat.near, mat.far)
    return far
end
function _web_material_depth_packing(mat)
    hasproperty(mat, :depth_packing) || return "basic"
    p = getproperty(mat, :depth_packing)
    p === :rgba && return "rgba"
    p === :rgb && return "rgb"
    p === :rg && return "rg"
    return "basic"
end
function _web_material_depth_packing_id(mat)
    p = _web_material_depth_packing(mat)
    p == "rgba" && return 1
    p == "rgb" && return 2
    p == "rg" && return 3
    return 0
end
# The viewer's toon banding without a gradient map: a positive step count is Diff3D's
# ceil(dotNL * steps) / steps quantisation, 0 three.js's default two-tone gradient
# (getGradientIrradiance, gradientmap_pars_fragment.glsl.js), which a `gradient_steps` of
# `nothing` or 0 (no explicit step request) selects.
function _web_material_toon_steps(mat)
    hasproperty(mat, :gradient_steps) || return 3.0
    steps = getproperty(mat, :gradient_steps)
    (steps === nothing || iszero(steps)) && return 0.0
    return max(Float64(steps), 1.0)
end
_web_material_sprite_rotation(mat) =
    hasproperty(mat, :rotation) ?
    _validated_material_sprite_rotation(getproperty(mat, :rotation)) : 0.0
_web_material_sprite_size_attenuation(mat) =
    hasproperty(mat, :size_attenuation) ? Bool(getproperty(mat, :size_attenuation)) : true
_web_material_point_size_attenuation(mat) =
    hasproperty(mat, :size_attenuation) ? Bool(getproperty(mat, :size_attenuation)) : true

@inline _web_texture_unit_byte(v) =
    round(Int, 255 * _texture_unit_interval_value(v))

@inline function _web_write_byte(io::IO, b::Int)
    if b >= 100
        h = b ÷ 100
        r = b - 100h
        write(io, UInt8(0x30 + h))
        write(io, UInt8(0x30 + r ÷ 10))
        write(io, UInt8(0x30 + r % 10))
    elseif b >= 10
        write(io, UInt8(0x30 + b ÷ 10))
        write(io, UInt8(0x30 + b % 10))
    else
        write(io, UInt8(0x30 + b))
    end
    return nothing
end

@inline function _web_write_texture_pixel!(io::IO, data::Array{Float64,3},
                                           y::Int, x::Int, channels::Int,
                                           first::Bool)
    r = data[y, x, 1]
    if channels == 2
        g = r
        b = r
        a = data[y, x, 2]
    else
        g = channels >= 3 ? data[y, x, 2] : r
        b = channels >= 3 ? data[y, x, 3] : r
        a = channels >= 4 ? data[y, x, 4] : 1.0
    end
    first || write(io, ',')
    _web_write_byte(io, _web_texture_unit_byte(r))
    write(io, ',')
    _web_write_byte(io, _web_texture_unit_byte(g))
    write(io, ',')
    _web_write_byte(io, _web_texture_unit_byte(b))
    write(io, ',')
    _web_write_byte(io, _web_texture_unit_byte(a))
    return false
end

function _web_write_texture_rgba_data(io::IO, data::Array{Float64,3};
                                      flip_y::Bool)
    H, W, C = size(data)
    write(io, '[')
    first = true
    if flip_y
        @inbounds for y in H:-1:1, x in 1:W
            first = _web_write_texture_pixel!(io, data, y, x, C, first)
        end
    else
        @inbounds for y in 1:H, x in 1:W
            first = _web_write_texture_pixel!(io, data, y, x, C, first)
        end
    end
    write(io, ']')
    return nothing
end

function _web_texture_json_sizehint(H::Int, W::Int)
    return 512 + _web_byte_array_sizehint(4 * H * W)
end

function _web_write_texture_json(io::IO, tex, num_buf::Vector{UInt8})
    tex isa Texture || (write(io, "null"); return nothing)
    _texture_validate_transform_parameters(tex)
    if tex.matrix_auto_update
        texture_update_matrix!(tex)
    else
        _texture_validate_matrix(tex.matrix)
    end
    H, W, C = size(tex.data)
    (H > 0 && W > 0 && C > 0) || (write(io, "null"); return nothing)
    wrap_s = _texture_wrap_symbol(tex.wrap_s)
    wrap_t = _texture_wrap_symbol(tex.wrap_t)
    filter = _texture_filter_symbol(tex.filter)
    min_filter = _texture_min_filter_symbol(tex.min_filter)
    mag_filter = _texture_mag_filter_symbol(tex.mag_filter)
    max_anisotropy = _texture_max_anisotropy(tex.max_anisotropy)
    tex_coord = _texture_tex_coord(tex.tex_coord)
    colorspace = _texture_colorspace_symbol(tex.colorspace)
    write(io, "{\"width\":")
    _web_print_int(io, W)
    write(io, ",\"height\":")
    _web_print_int(io, H)
    write(io, ",\"wrapS\":")
    _js_write_str(io, String(wrap_s))
    write(io, ",\"wrapT\":")
    _js_write_str(io, String(wrap_t))
    write(io, ",\"filter\":")
    _js_write_str(io, String(filter))
    write(io, ",\"minFilter\":")
    _js_write_str(io, String(min_filter))
    write(io, ",\"magFilter\":")
    _js_write_str(io, String(mag_filter))
    write(io, ",\"maxAnisotropy\":")
    _js_write_num(io, max_anisotropy, num_buf)
    write(io, ",\"colorspace\":")
    _js_write_str(io, String(colorspace))
    write(io, ",\"offset\":[")
    _js_write_num(io, tex.offset.x, num_buf)
    write(io, ',')
    _js_write_num(io, tex.offset.y, num_buf)
    write(io, "],\"repeat\":[")
    _js_write_num(io, tex.repeat.x, num_buf)
    write(io, ',')
    _js_write_num(io, tex.repeat.y, num_buf)
    write(io, "],\"rotation\":")
    _js_write_num(io, tex.rotation, num_buf)
    write(io, ",\"center\":[")
    _js_write_num(io, tex.center.x, num_buf)
    write(io, ',')
    _js_write_num(io, tex.center.y, num_buf)
    write(io, "],\"matrix\":")
    _js_write_array(io, tex.matrix.e, num_buf)
    write(io, ",\"matrixAutoUpdate\":")
    write(io, tex.matrix_auto_update ? "true" : "false")
    write(io, ",\"texCoord\":")
    _web_print_int(io, tex_coord)
    write(io, ",\"needsUpdate\":")
    write(io, tex.needs_update ? "true" : "false")
    write(io, ",\"data\":")
    _web_write_texture_rgba_data(io, tex.data; flip_y=true)
    if _web_texture_uploads_mipmaps(tex, H, W, min_filter)
        write(io, ",\"mipmaps\":[")
        for (level, mip) in enumerate(tex.mipmaps)
            level == 1 || write(io, ',')
            write(io, "{\"width\":")
            _web_print_int(io, size(mip, 2))
            write(io, ",\"height\":")
            _web_print_int(io, size(mip, 1))
            write(io, ",\"data\":")
            _web_write_texture_rgba_data(io, mip; flip_y=true)
            write(io, '}')
        end
        write(io, ']')
    end
    write(io, '}')
    return nothing
end

# Whether the viewer uploads the texture's own mip levels (`tex.mipmaps`, such
# as a KTX2 file's levels), as three.js uploads `texture.mipmaps`
# (WebGLTextures.js uploadTexture) instead of generating them: a
# power-of-two texture (WebGL 1 has no mipmaps for other sizes) with a mipmap
# minification filter whose levels are not the 2x2 box-filtered chain that
# generate_mipmaps! (and so every loader that generates levels) and the
# viewer's generateMipmap build. Other textures keep their payload. Level
# values are written as the base level's are (non-finite values as 0).
function _web_texture_uploads_mipmaps(tex::Texture, H::Int, W::Int, min_filter::Symbol)
    isempty(tex.mipmaps) && return false
    ispow2(H) && ispow2(W) && _texture_min_filter_uses_mipmaps(min_filter) || return false
    full = trailing_zeros(max(H, W))   # log2 of the larger power-of-two side
    length(tex.mipmaps) <= full ||
        throw(ArgumentError("save_webgl_html: a $(W)x$(H) texture has at most $full mip " *
                            "levels below the base; it has $(length(tex.mipmaps))"))
    for (level, mip) in enumerate(tex.mipmaps)
        h, w = max(1, H >> level), max(1, W >> level)
        size(mip, 1) == h && size(mip, 2) == w && 1 <= size(mip, 3) <= 4 ||
            throw(ArgumentError("save_webgl_html: texture mip level $level is " *
                                "$(size(mip, 2))x$(size(mip, 1))x$(size(mip, 3)); WebGL needs " *
                                "$(w)x$(h) with 1 to 4 channels"))
    end
    return !_web_mipmaps_are_generated(tex.data, tex.mipmaps, full)
end

# Whether `mipmaps` is the chain generate_mipmaps! builds from `data` (the same
# levels by the same filter, generate_mipmaps! in textures.jl), built one level
# at a time so authored levels stop the comparison at the first difference.
function _web_mipmaps_are_generated(data::Array{Float64,3}, mipmaps, full::Int)
    length(mipmaps) == full || return false   # generate_mipmaps! goes down to 1x1
    cur = data
    for mip in mipmaps
        H, W, C = size(cur)
        nh = max(H ÷ 2, 1); nw = max(W ÷ 2, 1)
        nxt = iseven(H) && iseven(W) ? _box_mipmap_even(cur, nh, nw, C) :
              _box_mipmap_weighted(cur, nh, nw, C)
        nxt == mip || return false
        cur = nxt
    end
    return true
end

function _web_write_texture_json(io::IO, tex)
    return _web_write_texture_json(io, tex, _web_num_buffer())
end

function _web_texture_json(tex)
    tex isa Texture || return "null"
    H, W, C = size(tex.data)
    (H > 0 && W > 0 && C > 0) || return "null"
    io = IOBuffer(sizehint=_web_texture_json_sizehint(H, W))
    _web_write_texture_json(io, tex, _web_num_buffer())
    return String(take!(io))
end

function _web_write_cube_level_json(io::IO, data::Array{Float64,3},
                                    num_buf::Vector{UInt8})
    H, W, C = size(data)
    write(io, "{\"width\":")
    _js_write_num(io, W, num_buf)
    write(io, ",\"height\":")
    _js_write_num(io, H, num_buf)
    write(io, ",\"data\":")
    _web_write_texture_rgba_data(io, data; flip_y=false)
    write(io, '}')
    return nothing
end

function _web_write_cube_level_json(io::IO, data::Array{Float64,3})
    return _web_write_cube_level_json(io, data, _web_num_buffer())
end

function _web_cube_face_json_sizehint(tex)
    tex isa Texture || return 4
    H, W, C = size(tex.data)
    (H > 0 && W > 0 && C > 0) || return 4
    hint = _web_texture_json_sizehint(H, W)
    for mip in tex.mipmaps
        if ndims(mip) == 3 && all(size(mip) .> 0)
            hint = min(_WEB_JSON_ARRAY_SIZEHINT_LIMIT,
                       hint + _web_texture_json_sizehint(size(mip, 1), size(mip, 2)) + 1)
        end
    end
    return hint
end

function _web_env_json_sizehint(env::CubeTexture)
    hint = 64 + _web_nested_num_array_sizehint(length(env.faces), 3)
    for face in env.faces
        hint = min(_WEB_JSON_ARRAY_SIZEHINT_LIMIT, hint + _web_cube_face_json_sizehint(face))
    end
    return hint
end

function _web_write_cube_face_json(io::IO, tex, num_buf::Vector{UInt8})
    if !(tex isa Texture)
        write(io, "null")
        return nothing
    end
    H, W, C = size(tex.data)
    if !(H > 0 && W > 0 && C > 0)
        write(io, "null")
        return nothing
    end
    _texture_wrap_symbol(tex.wrap_s)
    _texture_wrap_symbol(tex.wrap_t)
    filter = _texture_filter_symbol(tex.filter)
    min_filter = _texture_min_filter_symbol(tex.min_filter)
    mag_filter = _texture_mag_filter_symbol(tex.mag_filter)
    max_anisotropy = _texture_max_anisotropy(tex.max_anisotropy)
    colorspace = _texture_colorspace_symbol(tex.colorspace)
    write(io, "{\"width\":")
    _js_write_num(io, W, num_buf)
    write(io, ",\"height\":")
    _js_write_num(io, H, num_buf)
    write(io, ",\"data\":")
    _web_write_texture_rgba_data(io, tex.data; flip_y=false)
    write(io, ",\"filter\":")
    _js_write_symbol(io, filter)
    write(io, ",\"minFilter\":")
    _js_write_symbol(io, min_filter)
    write(io, ",\"magFilter\":")
    _js_write_symbol(io, mag_filter)
    write(io, ",\"maxAnisotropy\":")
    _js_write_num(io, max_anisotropy, num_buf)
    write(io, ",\"colorspace\":")
    _js_write_symbol(io, colorspace)
    write(io, ",\"mipmaps\":[")
    first = true
    for mip in tex.mipmaps
        if ndims(mip) == 3 && all(size(mip) .> 0)
            first ? (first = false) : write(io, ',')
            _web_write_cube_level_json(io, mip, num_buf)
        end
    end
    write(io, "]}")
    return nothing
end

function _web_write_cube_face_json(io::IO, tex)
    return _web_write_cube_face_json(io, tex, _web_num_buffer())
end

function _web_cube_face_json(tex)
    io = IOBuffer(sizehint=_web_cube_face_json_sizehint(tex))
    _web_write_cube_face_json(io, tex, _web_num_buffer())
    return String(take!(io))
end

function _web_material_texture(mat)
    if hasproperty(mat, :map)
        tex = getproperty(mat, :map)
        tex isa Texture && return tex
    end
    return nothing
end

# Mutable so the registries pass by reference: drawable writers hand them to
# calls that dispatch on `Any`-typed material maps, which would otherwise box an
# immutable registry on every call.
mutable struct _WebTextureRegistry
    const ids::IdDict{Texture,Int}
    const textures::Vector{Texture}
end

mutable struct _WebCubeTextureRegistry
    const ids::IdDict{CubeTexture,Int}
    const textures::Vector{CubeTexture}
end

_web_texture_registry() = _WebTextureRegistry(IdDict{Texture,Int}(), Texture[])
_web_cube_texture_registry() =
    _WebCubeTextureRegistry(IdDict{CubeTexture,Int}(), CubeTexture[])

function _web_register_texture!(registry::_WebTextureRegistry, tex)
    tex isa Texture || return nothing
    haskey(registry.ids, tex) && return nothing
    registry.ids[tex] = length(registry.textures) + 1
    push!(registry.textures, tex)
    return nothing
end

function _web_register_material_textures!(registry::_WebTextureRegistry, mat)
    _web_register_texture!(registry, _web_material_texture(mat))
    _web_register_texture!(registry, _web_material_alpha_texture(mat))
    _web_register_texture!(registry, _web_material_emissive_texture(mat))
    _web_register_texture!(registry, _web_material_ao_texture(mat))
    _web_register_texture!(registry, _web_material_light_texture(mat))
    _web_register_texture!(registry, _web_material_roughness_texture(mat))
    _web_register_texture!(registry, _web_material_metalness_texture(mat))
    _web_register_texture!(registry, _web_material_normal_slot_texture(mat))
    _web_register_texture!(registry, _web_material_matcap_texture(mat))
    _web_register_texture!(registry, _web_material_gradient_texture(mat))
    _web_register_texture!(registry, _web_material_clearcoat_texture(mat))
    _web_register_texture!(registry, _web_material_clearcoat_roughness_texture(mat))
    _web_register_texture!(registry, _web_material_clearcoat_normal_texture(mat))
    _web_register_texture!(registry, _web_material_transmission_texture(mat))
    _web_register_texture!(registry, _web_material_thickness_texture(mat))
    _web_register_texture!(registry, _web_material_sheen_color_texture(mat))
    _web_register_texture!(registry, _web_material_sheen_roughness_texture(mat))
    _web_register_texture!(registry, _web_material_iridescence_texture(mat))
    _web_register_texture!(registry, _web_material_iridescence_thickness_texture(mat))
    _web_register_texture!(registry, _web_material_specular_intensity_texture(mat))
    _web_register_texture!(registry, _web_material_specular_color_texture(mat))
    _web_register_texture!(registry, _web_material_anisotropy_texture(mat))
    _web_register_texture!(registry, _web_material_irradiance_texture(mat))
    mat isa ShaderMaterial &&
        foreach(t -> _web_register_texture!(registry, t), _web_shader_uniform_textures(mat))
    return nothing
end

function _web_register_env_texture!(registry::_WebCubeTextureRegistry, env)
    env isa CubeTexture || return nothing
    haskey(registry.ids, env) && return nothing
    registry.ids[env] = length(registry.textures) + 1
    push!(registry.textures, env)
    return nothing
end

function _web_register_material_env_textures!(registry::_WebCubeTextureRegistry, mat)
    _web_register_env_texture!(registry, _web_material_env_texture(mat))
    return nothing
end

function _web_write_texture_or_ref_json(io::IO, tex, num_buf::Vector{UInt8},
                                        registry::Union{Nothing,_WebTextureRegistry})
    if registry !== nothing && tex isa Texture
        id = get(registry.ids, tex, 0)
        if id != 0
            write(io, "{\"ref\":")
            _web_print_int(io, id)
            write(io, '}')
            return nothing
        end
    end
    _web_write_texture_json(io, tex, num_buf)
    return nothing
end

function _web_write_env_or_ref_json(io::IO, env, num_buf::Vector{UInt8},
                                    registry::Union{Nothing,_WebCubeTextureRegistry})
    if registry !== nothing && env isa CubeTexture
        id = get(registry.ids, env, 0)
        if id != 0
            write(io, "{\"ref\":")
            _web_print_int(io, id)
            write(io, '}')
            return nothing
        end
    end
    _web_write_env_json(io, env, num_buf)
    return nothing
end

function _web_write_env_texture_registry_json(io::IO,
                                              registry::_WebCubeTextureRegistry,
                                              num_buf::Vector{UInt8})
    write(io, '[')
    for (i, env) in enumerate(registry.textures)
        i == 1 || write(io, ',')
        write(io, "{\"id\":")
        _web_print_int(io, i)
        write(io, ",\"texture\":")
        _web_write_env_json(io, env, num_buf)
        write(io, '}')
    end
    write(io, ']')
    return nothing
end

function _web_write_texture_registry_json(io::IO, registry::_WebTextureRegistry,
                                          num_buf::Vector{UInt8})
    write(io, '[')
    for (i, tex) in enumerate(registry.textures)
        i == 1 || write(io, ',')
        write(io, "{\"id\":")
        _web_print_int(io, i)
        write(io, ",\"texture\":")
        _web_write_texture_json(io, tex, num_buf)
        write(io, '}')
    end
    write(io, ']')
    return nothing
end

const WEB_SHADOW_RESOLUTION = 64
const WEB_MAX_SHADOW_PCF_RADIUS = 4

function _web_shadow_pcf_radius(light, fallback::Integer)
    r = _light_shadow_pcf_radius(light, fallback)
    r <= WEB_MAX_SHADOW_PCF_RADIUS ||
        throw(ArgumentError("compact WebGL shadow_pcf_radius supports 0:$(WEB_MAX_SHADOW_PCF_RADIUS), got $r"))
    return r
end

function _web_shadow_json_sizehint(depth::AbstractMatrix)
    return 512 + _web_num_array_sizehint(16) + _web_byte_array_sizehint(length(depth))
end

@inline function _web_shadow_depth_byte(depth)
    z = isfinite(depth) ? clamp((depth + 1.0) * 0.5, 0.0, 1.0) : 1.0
    return round(Int, 255z)
end

function _web_write_shadow_depth_data(io::IO, depth::AbstractMatrix)
    H, W = size(depth)
    write(io, '[')
    first = true
    @inbounds for y in H:-1:1, x in 1:W
        first ? (first = false) : write(io, ',')
        _web_write_byte(io, _web_shadow_depth_byte(depth[y, x]))
    end
    write(io, ']')
    return nothing
end

function _web_shadow_json(scene::Scene, light::Union{DirectionalLight,PointLight,SpotLight};
                          shadow_mode::Symbol=:static,
                          clipping_planes=_NO_PLANES)
    (hasproperty(light, :cast_shadow) && getproperty(light, :cast_shadow)) || return "null"
    shadow_mode === :none && return "null"
    # A point light casts in every direction: three.js PointLightShadow renders six cube faces
    # (WebGLShadowMap.js), as the CPU pass does (_point_shadow_cube). One precomputed 2D map
    # covers only the 90-degree frustum aimed at the scene centre, so a static point shadow
    # uses the viewer's six-face path, drawn once per rendered frame.
    light isa PointLight && shadow_mode === :static && (shadow_mode = :point_dynamic)
    if shadow_mode === :directional_dynamic || shadow_mode === :spot_dynamic ||
       shadow_mode === :point_dynamic
        if shadow_mode === :directional_dynamic
            light isa DirectionalLight || return "null"
            typ = "directionalDynamic"
        elseif shadow_mode === :spot_dynamic
            light isa SpotLight || return "null"
            typ = "spotDynamic"
        else
            light isa PointLight || return "null"
            typ = "pointDynamic"
        end
        pcf = _web_shadow_pcf_radius(light, shadow_mode === :point_dynamic ? 0 : 1)
        bias = _light_shadow_bias(light, 3e-3) * 0.5
        return "{" *
               "\"type\":" * _js_str(typ) *
               ",\"size\":" * string(WEB_SHADOW_RESOLUTION) *
               ",\"bias\":" * _js_num(bias) *
               ",\"pcfRadius\":" * string(pcf) *
               ",\"matrix\":" * _js_mat(Mat4()) *
               _web_shadow_settings_json(light) *
               "}"
    end
    shadow_mode === :static || return "null"
    pcf = _web_shadow_pcf_radius(light, 1)
    sm = _compute_single_shadow_map(scene, light; resolution=WEB_SHADOW_RESOLUTION,
                            bias=_light_shadow_bias(light, 3e-3), pcf_radius=pcf,
                            clipping_planes=clipping_planes)
    W = size(sm.depth, 2)
    io = IOBuffer(sizehint=_web_shadow_json_sizehint(sm.depth))
    num_buf = _web_num_buffer()
    write(io, "{\"type\":")
    _js_write_str(io, light isa DirectionalLight ? "directionalStatic" :
                      light isa PointLight ? "pointStatic" : "spotStatic")
    write(io, ",\"size\":")
    _web_print_int(io, W)
    write(io, ",\"bias\":")
    _js_write_num(io, sm.bias * 0.5, num_buf)
    write(io, ",\"pcfRadius\":")
    _web_print_int(io, sm.pcf_radius)
    write(io, ",\"matrix\":")
    _js_write_mat(io, sm.light_vp, num_buf)
    write(io, ",\"data\":")
    _web_write_shadow_depth_data(io, sm.depth)
    write(io, _web_shadow_settings_json(light))
    write(io, '}')
    return String(take!(io))
end

# three.js LightShadow.intensity and normalBias (getShadow's mix(1, shadow, intensity) and
# shadowmap_vertex.glsl.js's normal offset), written only when they differ from the defaults
# 1 and 0 so exports without them keep their bytes.
function _web_shadow_settings_json(light)
    intensity = _light_shadow_intensity(light)
    normal_bias = _light_shadow_normal_bias(light)
    out = ""
    intensity == 1.0 || (out *= ",\"intensity\":" * _js_num(intensity))
    iszero(normal_bias) || (out *= ",\"normalBias\":" * _js_num(normal_bias))
    return out
end

function _web_visible_or_forced(obj::AbstractObject3D, force_ids::Set{Int})
    all_visible = true
    current = obj
    while current !== nothing
        all_visible &= is_visible(current)
        current.id in force_ids && return true
        current = get_parent(current)
    end
    return all_visible
end

function _web_light_visibility_json(light::AbstractLight,
                                    visibility_target_ids::AbstractVector{Int},
                                    visibility_values::AbstractVector{Bool};
                                    visibility_extra_id::Int=0,
                                    visibility_extra_value::Bool=false)
    io = IOBuffer(sizehint=128)
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    return String(take!(io))
end

function _web_write_light_visibility_json(io::IO, light::AbstractLight,
                                          visibility_target_ids::AbstractVector{Int},
                                          visibility_values::AbstractVector{Bool};
                                          visibility_extra_id::Int=0,
                                          visibility_extra_value::Bool=false)
    write(io, ",\"visibilityStates\":")
    if isempty(visibility_target_ids)
        id = visibility_extra_id == 0 ? light.id : visibility_extra_id
        visible = visibility_extra_id == 0 ? is_visible(light) : visibility_extra_value
        _web_write_visibility_states_json(io, Int[], Bool[]; extra_id=id,
                                          extra_value=visible)
    else
        _web_write_visibility_states_json(io, visibility_target_ids, visibility_values;
                                          extra_id=visibility_extra_id,
                                          extra_value=visibility_extra_value)
    end
    return nothing
end

function _web_write_validated_light_common_json(
        io::IO, typ::AbstractString, light::AbstractLight,
        num_buf::Vector{UInt8})
    write(io, "{\"type\":")
    _js_write_str(io, typ)
    write(io, ",\"id\":")
    _js_write_int(io, light.id, num_buf)
    write(io, ",\"name\":")
    _js_write_str(io, light.name)
    write(io, ",\"visible\":")
    write(io, is_visible(light) ? "true" : "false")
    _web_write_layer_mask(io, light, num_buf)
    if light isa DirectionalLight || light isa SpotLight
        write(io, ",\"rotationDriven\":", light.rotation_driven ? "true" : "false")
    end
    return nothing
end

function _web_write_light_json(io::IO, light::AmbientLight;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    _web_write_validated_light_common_json(io, "ambient", light, num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, light.color, num_buf)
    write(io, ",\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

function _web_write_light_json(io::IO, light::DirectionalLight, scene::Scene;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    pos = _light_world_position(light)
    target = _light_world_target(light)
    dir = _direction_between(target, pos)
    _web_write_validated_light_common_json(io, "directional", light, num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, light.color, num_buf)
    write(io, ",\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    write(io, ",\"position\":")
    _js_write_vec(io, pos, num_buf)
    write(io, ",\"target\":")
    _js_write_vec(io, target, num_buf)
    write(io, ",\"direction\":")
    _js_write_vec(io, dir, num_buf)
    write(io, ",\"castShadow\":")
    write(io, light.cast_shadow ? "true" : "false")
    write(io, ",\"shadow\":")
    write(io, _web_shadow_json(scene, light; shadow_mode=shadow_mode,
                               clipping_planes=clipping_planes))
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

function _web_write_light_json(io::IO, light::PointLight, scene::Scene;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    _web_write_validated_light_common_json(io, "point", light, num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, light.color, num_buf)
    write(io, ",\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    write(io, ",\"position\":")
    _js_write_vec(io, _light_world_position(light), num_buf)
    write(io, ",\"distance\":")
    _js_write_num(io, light.distance, num_buf)
    write(io, ",\"decay\":")
    _js_write_num(io, light.decay, num_buf)
    write(io, ",\"castShadow\":")
    write(io, light.cast_shadow ? "true" : "false")
    write(io, ",\"shadow\":")
    write(io, _web_shadow_json(scene, light; shadow_mode=shadow_mode,
                               clipping_planes=clipping_planes))
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

function _web_write_light_json(io::IO, light::SpotLight, scene::Scene;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    pos = _light_world_position(light)
    target = _light_world_target(light)
    dir = _direction_between(pos, target)
    penumbra = clamp(Float64(light.penumbra), 0.0, 1.0)
    cone = clamp(Float64(light.angle), 0.0, pi)
    inner = cone * (1.0 - penumbra)
    _web_write_validated_light_common_json(io, "spot", light, num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, light.color, num_buf)
    write(io, ",\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    write(io, ",\"position\":")
    _js_write_vec(io, pos, num_buf)
    write(io, ",\"target\":")
    _js_write_vec(io, target, num_buf)
    write(io, ",\"direction\":")
    _js_write_vec(io, dir, num_buf)
    write(io, ",\"distance\":")
    _js_write_num(io, light.distance, num_buf)
    write(io, ",\"decay\":")
    _js_write_num(io, light.decay, num_buf)
    write(io, ",\"angle\":")
    _js_write_num(io, light.angle, num_buf)
    write(io, ",\"penumbra\":")
    _js_write_num(io, light.penumbra, num_buf)
    write(io, ",\"coneCos\":")
    _js_write_num(io, cos(cone), num_buf)
    write(io, ",\"penumbraCos\":")
    _js_write_num(io, cos(inner), num_buf)
    write(io, ",\"castShadow\":")
    write(io, light.cast_shadow ? "true" : "false")
    write(io, ",\"shadow\":")
    write(io, _web_shadow_json(scene, light; shadow_mode=shadow_mode,
                               clipping_planes=clipping_planes))
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

function _web_write_light_json(io::IO, light::HemisphereLight;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    _web_write_validated_light_common_json(io, "hemisphere", light, num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, light.color, num_buf)
    write(io, ",\"groundColor\":")
    _js_write_color(io, light.ground_color, num_buf)
    write(io, ",\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    # Sky axis: the normalized world position (WebGLLights.js hemisphere
    # `direction.setFromMatrixPosition(matrixWorld)`; zero stays zero).
    write(io, ",\"direction\":")
    _js_write_vec(io, _hemisphere_direction(light), num_buf)
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

function _web_write_light_json(io::IO, light::RectAreaLight;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    pos = _light_world_position(light)
    forward = _direction_between(pos, light.target)
    ref = abs(forward.y) < 0.95 ? Vec3(0.0, 1.0, 0.0) : Vec3(1.0, 0.0, 0.0)
    u = normalize(cross(ref, forward))
    v = cross(forward, u)
    _web_write_validated_light_common_json(io, "rectArea", light, num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, light.color, num_buf)
    write(io, ",\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    write(io, ",\"position\":")
    _js_write_vec(io, pos, num_buf)
    write(io, ",\"target\":")
    _js_write_vec(io, light.target, num_buf)
    write(io, ",\"forward\":")
    _js_write_vec(io, forward, num_buf)
    write(io, ",\"u\":")
    _js_write_vec(io, u, num_buf)
    write(io, ",\"v\":")
    _js_write_vec(io, v, num_buf)
    write(io, ",\"width\":")
    _js_write_num(io, light.width, num_buf)
    write(io, ",\"height\":")
    _js_write_num(io, light.height, num_buf)
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

function _web_write_light_json(io::IO, light::LightProbe;
                               visibility_target_ids::AbstractVector{Int}=Int[],
                               visibility_values::AbstractVector{Bool}=Bool[],
                               visibility_extra_id::Int=0,
                               visibility_extra_value::Bool=false,
                               shadow_mode::Symbol=:static,
                               clipping_planes=_NO_PLANES,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    _validate_light_object(light)
    _web_write_validated_light_common_json(io, "lightProbe", light, num_buf)
    write(io, ",\"position\":")
    _js_write_vec(io, _light_world_position(light), num_buf)
    write(io, ",\"coeffs\":[")
    for (i, coeff) in enumerate(light.coeffs)
        i == 1 || write(io, ',')
        _js_write_color(io, coeff, num_buf)
    end
    write(io, "],\"intensity\":")
    _js_write_num(io, light.intensity, num_buf)
    # render! clamps each probe's order-1 term on its own (shading.jl _fill_color);
    # one that is non-negative for every normal sums into the viewer's unclamped term.
    _web_light_probe_order1_nonnegative(light) && write(io, ",\"order1NonNegative\":true")
    if _light_probe_has_sh(light)
        write(io, ",\"sh\":[")
        for (i, coeff) in enumerate(light.sh)
            i == 1 || write(io, ',')
            _js_write_color(io, coeff, num_buf)
        end
        write(io, ']')
    end
    _web_write_light_visibility_json(io, light, visibility_target_ids, visibility_values;
                                     visibility_extra_id=visibility_extra_id,
                                     visibility_extra_value=visibility_extra_value)
    write(io, '}')
    return true
end

_web_write_light_json(io::IO, light::AbstractLight; kwargs...) = false

# DC + d.n >= 0 for every unit normal n exactly when |d| <= DC, channel by channel.
function _web_light_probe_order1_nonnegative(light::LightProbe)
    dc, x, y, z = light.coeffs
    return hypot(x.r, y.r, z.r) <= dc.r && hypot(x.g, y.g, z.g) <= dc.g &&
           hypot(x.b, y.b, z.b) <= dc.b
end

_web_write_light_json(io::IO, light::AbstractLight, scene::Scene; kwargs...) =
    _web_write_light_json(io, light; kwargs...)

_web_light_exported(light::AbstractLight) =
    light isa AmbientLight || light isa DirectionalLight || light isa PointLight ||
    light isa SpotLight || light isa HemisphereLight || light isa RectAreaLight ||
    light isa LightProbe

function _web_light_json(light::AbstractLight, args...; kwargs...)
    io = IOBuffer(sizehint=1024)
    _web_write_light_json(io, light, args...; kwargs...) || return nothing
    return String(take!(io))
end

function _web_has_view_dependent_drawables(root::AbstractObject3D)
    root isa LOD && root.auto_update && return true
    _web_is_drawable(root) && _object_layer_mask(root) != _DEFAULT_OBJECT_LAYER_MASK && return true
    return any(_web_has_view_dependent_drawables, get_children(root))
end

function _web_write_lights_json(io::IO, scene::Scene, force_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                stale_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                dynamic_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                dynamic_spot_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                dynamic_point_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET;
                                clipping_planes=_NO_PLANES,
                                num_buf::Vector{UInt8}=_web_num_buffer())
    # Unpruned traversal (collect_lights skips invisible subtrees): lights whose
    # own visibility or ancestor visibility is animated (force_ids) must be
    # exported even while currently hidden. Statically hidden lights are dropped
    # to match the CPU renderer's hierarchical visibility.
    write(io, '[')
    first = true
    layered_shadows = _web_has_view_dependent_drawables(scene)
    ancestor_ids = Int[]
    ancestor_visibility = Bool[]
    function visit(obj::AbstractObject3D, ancestors_visible::Bool, ancestor_forced::Bool)
        obj_visible = is_visible(obj)
        forced = ancestor_forced || obj.id in force_ids
        if obj isa AbstractLight && ((ancestors_visible && obj_visible) || forced)
            shadow_mode = if layered_shadows && obj isa DirectionalLight && object_casts_shadow(obj)
                :directional_dynamic
            elseif layered_shadows && obj isa SpotLight && object_casts_shadow(obj)
                :spot_dynamic
            elseif layered_shadows && obj isa PointLight && object_casts_shadow(obj)
                :point_dynamic
            elseif obj.id in dynamic_shadow_ids
                :directional_dynamic
            elseif obj.id in dynamic_spot_shadow_ids
                :spot_dynamic
            elseif obj.id in dynamic_point_shadow_ids
                :point_dynamic
            elseif obj.id in stale_shadow_ids
                :none
            else
                :static
            end
            if _web_light_exported(obj)
                first ? (first = false) : write(io, ',')
                _web_write_light_json(io, obj, scene;
                                      visibility_target_ids=ancestor_ids,
                                      visibility_values=ancestor_visibility,
                                      visibility_extra_id=obj.id,
                                      visibility_extra_value=obj_visible,
                                      shadow_mode=shadow_mode,
                                      clipping_planes=clipping_planes,
                                      num_buf=num_buf)
            end
        end
        push!(ancestor_ids, obj.id)
        push!(ancestor_visibility, obj_visible)
        child_ancestors_visible = ancestors_visible && obj_visible
        for child in get_children(obj)
            visit(child, child_ancestors_visible, forced)
        end
        pop!(ancestor_ids)
        pop!(ancestor_visibility)
    end
    visit(scene, true, false)
    write(io, ']')
    return nothing
end

function _web_lights_json(scene::Scene, force_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                          stale_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                          dynamic_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                          dynamic_spot_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                          dynamic_point_shadow_ids::Set{Int}=_WEB_EMPTY_ID_SET;
                          clipping_planes=_NO_PLANES)
    io = IOBuffer()
    _web_write_lights_json(io, scene, force_ids, stale_shadow_ids,
                           dynamic_shadow_ids, dynamic_spot_shadow_ids,
                           dynamic_point_shadow_ids;
                           clipping_planes=clipping_planes)
    return String(take!(io))
end

function _web_positions(obj, geo::BufferGeometry)
    obj isa SkinnedMesh && return geo.positions
    morphed_positions = _object_morph_positions(obj, geo)
    if morphed_positions !== nothing
        return morphed_positions
    end
    return geo.positions
end

function _web_write_tangent_json(io::IO, geo::BufferGeometry, num_buf::Vector{UInt8})
    attr = _geometry_attribute_for_components(geo, :tangent, 4)
    if attr !== nothing
        _js_write_attribute_components_array(io, attr.data, attr.item_size, 4,
                                             geo.n_vertices, num_buf)
        return true
    end
    write(io, "null")
    return false
end

function _web_morph_position_target_count(geo::BufferGeometry)
    i = 0
    while true
        name = _morph_position_symbol(i + 1)
        has_attribute(geo, name) || break
        attr = get_attribute(geo, name)
        _validate_morph_position_attribute(attr, name, geo.n_vertices)
        i += 1
    end
    return i
end

function _web_morph_vec3_target_count(geo::BufferGeometry, ::Val{:normal})
    i = 0
    while true
        name = _morph_normal_symbol(i + 1)
        has_attribute(geo, name) || break
        attr = get_attribute(geo, name)
        _validate_morph_vec3_attribute(attr, name, geo.n_vertices)
        i += 1
    end
    return i
end

function _web_morph_vec3_target_count(geo::BufferGeometry, ::Val{:tangent})
    i = 0
    while true
        name = _morph_tangent_symbol(i + 1)
        has_attribute(geo, name) || break
        attr = get_attribute(geo, name)
        _validate_morph_vec3_attribute(attr, name, geo.n_vertices)
        i += 1
    end
    return i
end

@noinline function _throw_web_morph_target_limit()
    throw(ArgumentError(
        "WebGL export morph target count must not exceed $_GEOMETRY_MAX_SUBDIVISIONS"))
end

function _web_morph_target_scan_limit(obj)
    limit = length(getproperty(obj, :morph_target_influences))
    hasproperty(obj, :morph_target_names) &&
        (limit = max(limit, length(getproperty(obj, :morph_target_names))))
    limit <= _GEOMETRY_MAX_SUBDIVISIONS || _throw_web_morph_target_limit()
    return limit
end

function _web_morph_target_counts(obj, geo::BufferGeometry)
    influences = getproperty(obj, :morph_target_influences)
    _validate_morph_influences(influences)
    isempty(geo.attributes) && return 0, 0, 0
    position_count = 0
    normal_count = 0
    tangent_count = 0
    declared_count = _web_morph_target_scan_limit(obj)
    ti = 1
    while true
        position_name = _morph_position_symbol(ti)
        has_position = has_attribute(geo, position_name)
        if has_position
            _validate_morph_position_attribute(
                get_attribute(geo, position_name), position_name, geo.n_vertices)
            position_count = ti
        end
        normal_name = _morph_normal_symbol(ti)
        has_normal = has_attribute(geo, normal_name)
        if has_normal
            _validate_morph_vec3_attribute(
                get_attribute(geo, normal_name), normal_name, geo.n_vertices)
            normal_count = ti
        end
        tangent_name = _morph_tangent_symbol(ti)
        has_tangent = has_attribute(geo, tangent_name)
        if has_tangent
            _validate_morph_vec3_attribute(
                get_attribute(geo, tangent_name), tangent_name, geo.n_vertices)
            tangent_count = ti
        end
        has_target = has_position || has_normal || has_tangent
        !has_target && ti > declared_count && break
        ti == _GEOMETRY_MAX_SUBDIVISIONS && return position_count, normal_count, tangent_count
        ti += 1
    end
    return position_count, normal_count, tangent_count
end

function _web_write_morph_position_targets(io::IO, geo::BufferGeometry, count::Int,
                                           num_buf::Vector{UInt8})
    write(io, '[')
    for i in 0:(count - 1)
        i == 0 || write(io, ',')
        name = _morph_position_symbol(i + 1)
        if has_attribute(geo, name)
            _js_write_array(io, get_attribute(geo, name).data, num_buf)
        else
            write(io, "null")
        end
    end
    write(io, ']')
    return nothing
end

function _web_write_morph_position_targets(io::IO, geo::BufferGeometry, count::Int)
    return _web_write_morph_position_targets(io, geo, count, _web_num_buffer())
end

function _web_write_morph_vec3_targets(io::IO, geo::BufferGeometry,
                                       ::Val{:normal}, count::Int,
                                       num_buf::Vector{UInt8})
    write(io, '[')
    for i in 0:(count - 1)
        i == 0 || write(io, ',')
        name = _morph_normal_symbol(i + 1)
        if has_attribute(geo, name)
            attr = get_attribute(geo, name)
            _js_write_attribute_components_array(io, attr.data, attr.item_size, 3,
                                                 geo.n_vertices, num_buf)
        else
            write(io, "null")
        end
    end
    write(io, ']')
    return nothing
end

function _web_write_morph_vec3_targets(io::IO, geo::BufferGeometry,
                                       ::Val{:tangent}, count::Int,
                                       num_buf::Vector{UInt8})
    write(io, '[')
    for i in 0:(count - 1)
        i == 0 || write(io, ',')
        name = _morph_tangent_symbol(i + 1)
        if has_attribute(geo, name)
            attr = get_attribute(geo, name)
            _js_write_attribute_components_array(io, attr.data, attr.item_size, 3,
                                                 geo.n_vertices, num_buf)
        else
            write(io, "null")
        end
    end
    write(io, ']')
    return nothing
end

function _web_write_morph_vec3_targets(io::IO, geo::BufferGeometry,
                                       kind::Val, count::Int)
    return _web_write_morph_vec3_targets(io, geo, kind, count, _web_num_buffer())
end

function _web_morph_targets_sizehint(obj, geo::BufferGeometry, target_count::Int,
                                     normal_count::Int, tangent_count::Int,
                                     has_morph_channels::Bool)
    n_nums = obj isa SkinnedMesh ? 0 : length(geo.positions)
    channel_count = _web_sizehint_add(
        target_count, _web_sizehint_add(normal_count, tangent_count))
    n_nums = _web_sizehint_add(
        n_nums, _web_sizehint_mul(_web_sizehint_mul(3, geo.n_vertices), channel_count))
    has_morph_channels &&
        (n_nums = _web_sizehint_add(n_nums, length(obj.morph_target_influences)))
    return 256 + _web_num_array_sizehint(n_nums)
end

function _web_write_morph_targets_json_validated(
        io::IO, obj, geo::BufferGeometry, num_buf::Vector{UInt8}, counts)
    counts === nothing &&
        (write(io, "\"morphTargets\":[],\"morphWeights\":[]"); return nothing)
    target_count, normal_count, tangent_count = counts
    has_morph_channels = target_count > 0 || normal_count > 0 || tangent_count > 0
    if !(obj isa SkinnedMesh)
        write(io, "\"basePositions\":")
        _js_write_array(io, geo.positions, num_buf)
        write(io, ',')
    end
    write(io, "\"morphTargets\":")
    _web_write_morph_position_targets(io, geo, target_count, num_buf)
    write(io, ",\"morphNormals\":")
    _web_write_morph_vec3_targets(io, geo, Val(:normal), normal_count, num_buf)
    write(io, ",\"morphTangents\":")
    _web_write_morph_vec3_targets(io, geo, Val(:tangent), tangent_count, num_buf)
    write(io, ",\"morphWeights\":")
    _js_write_array(io, has_morph_channels ? obj.morph_target_influences : Float64[],
                    num_buf)
    return nothing
end

function _web_write_morph_targets_json(io::IO, obj, geo::BufferGeometry,
                                       num_buf::Vector{UInt8})
    counts = hasproperty(obj, :morph_target_influences) ?
        _web_morph_target_counts(obj, geo) : nothing
    return _web_write_morph_targets_json_validated(io, obj, geo, num_buf, counts)
end

function _web_morph_targets_json(obj, geo::BufferGeometry)
    hasproperty(obj, :morph_target_influences) ||
        return "\"morphTargets\":[],\"morphWeights\":[]"
    counts = _web_morph_target_counts(obj, geo)
    target_count, normal_count, tangent_count = counts
    has_morph_channels = target_count > 0 || normal_count > 0 || tangent_count > 0
    io = IOBuffer(sizehint=_web_morph_targets_sizehint(obj, geo, target_count,
                                                       normal_count, tangent_count,
                                                       has_morph_channels))
    _web_write_morph_targets_json_validated(
        io, obj, geo, _web_num_buffer(), counts)
    return String(take!(io))
end

function _web_skin_json_sizehint(obj::SkinnedMesh, geo::BufferGeometry)
    n_bones = length(obj.skeleton.bones)
    n_float_nums = length(geo.positions)
    n_float_nums = _web_sizehint_add(n_float_nums, _web_sizehint_mul(4, geo.n_vertices))
    n_float_nums = _web_sizehint_add(n_float_nums, _web_sizehint_mul(32, n_bones))
    n_float_nums = _web_sizehint_add(n_float_nums, 32)
    n_index_nums = _web_sizehint_mul(4, geo.n_vertices)
    overhead = _web_sizehint_add(1024, _web_sizehint_mul(96, n_bones))
    return _web_sizehint_add(_web_sizehint_add(overhead, _web_num_array_sizehint(n_float_nums)),
                             _web_byte_array_sizehint(n_index_nums))
end

# World matrices of `obj` and its ancestors, memoised in `worlds`: each is
# world(parent) * local, the product compute_world_matrix forms, so the values are
# bit-identical while a skeleton costs one matrix product per distinct ancestor
# instead of one root walk per bone.
function _web_memo_world_matrix!(worlds::IdDict{AbstractObject3D,Mat4{Float64}},
                                 obj::AbstractObject3D)
    cached = get(worlds, obj, nothing)
    cached === nothing || return cached
    chain = AbstractObject3D[]
    node = obj
    while node !== nothing && !haskey(worlds, node)
        push!(chain, node)
        node = get_parent(node)
    end
    world = node === nothing ? nothing : worlds[node]
    for link in Iterators.reverse(chain)
        local_matrix = compute_local_matrix(link)
        world = world === nothing ? local_matrix : world * local_matrix
        worlds[link] = world
    end
    return world
end

# The viewer composes a node's matrix as T(basePosition) R S. A node with a
# three.js `pivot` exports the translation of its local matrix,
# position + pivot - R S pivot (Object3D.updateMatrix), which gives the same
# matrix; `_web_validate_pivot_tracks` refuses animating its transform.
function _web_base_position(obj::AbstractObject3D)
    _object_pivot(obj) === nothing && return get_position(obj)
    local_matrix = compute_local_matrix(obj)
    return Vec3(local_matrix.e[13], local_matrix.e[14], local_matrix.e[15])
end

# An animated position, rotation or scale would move a pivoted node's
# translation every frame, which the viewer's T R S composition cannot follow.
function _web_validate_pivot_tracks(clip)
    for track in clip.tracks
        target = hasproperty(track, :target) ? track.target : nothing
        target isa AbstractObject3D && hasproperty(track, :property) || continue
        _object_pivot(target) === nothing && continue
        track.property in (:position, :rotation, :quaternion, :scale) &&
            throw(ArgumentError("WebGL export cannot animate the $(track.property) of an object " *
                                "with a pivot (clip $(repr(clip.name))); the CPU renderers can"))
    end
    return nothing
end

function _web_write_bone_json(io::IO, bone::Bone, num_buf::Vector{UInt8},
                              worlds::IdDict{AbstractObject3D,Mat4{Float64}}=
                                  IdDict{AbstractObject3D,Mat4{Float64}}())
    rot = get_rotation(bone)
    parent = get_parent(bone)
    parent_id = parent === nothing ? 0 : parent.id
    parent_matrix = parent === nothing ? Mat4() : _web_memo_world_matrix!(worlds, parent)
    write(io, "{\"id\":")
    _web_print_int(io, bone.id)
    write(io, ",\"name\":")
    _js_write_str(io, bone.name)
    write(io, ",\"parentId\":")
    _web_print_int(io, parent_id)
    write(io, ",\"matrix\":")
    _js_write_mat(io, _web_memo_world_matrix!(worlds, bone), num_buf)
    write(io, ",\"parentMatrix\":")
    _js_write_mat(io, parent_matrix, num_buf)
    write(io, ",\"basePosition\":")
    _js_write_vec(io, _web_base_position(bone), num_buf)
    write(io, ",\"baseEuler\":")
    _js_write_vec(io, Vec3(rot.x, rot.y, rot.z), num_buf)
    write(io, ",\"baseEulerOrder\":")
    _js_write_str(io, String(rot.order))
    write(io, ",\"baseScale\":")
    _js_write_vec(io, get_scale(bone), num_buf)
    write(io, ",\"baseQuaternion\":")
    _js_write_quat(io, quat_from_euler(rot.x, rot.y, rot.z; order=rot.order), num_buf)
    write(io, '}')
    return nothing
end

function _web_write_skin_json(io::IO, obj, geo::BufferGeometry, num_buf::Vector{UInt8})
    obj isa SkinnedMesh || (write(io, "\"skin\":null"); return nothing)
    _validate_skinned_mesh(obj, "SkinnedMesh")
    write(io, "\"basePositions\":")
    _js_write_array(io, geo.positions, num_buf)
    write(io, ",\"bindMode\":")
    _js_write_str(io, String(obj.bind_mode))
    write(io, ",\"bindMatrix\":")
    _js_write_mat(io, obj.bind_matrix, num_buf)
    write(io, ",\"bindMatrixInverse\":")
    _js_write_mat(io, _skinned_bind_matrix_inverse(obj), num_buf)
    write(io, ",\"skin\":{\"indices\":")
    _js_write_skin_indices_array(io, obj.skin_indices, num_buf)
    write(io, ",\"weights\":")
    _js_write_skin_weights_array(io, obj.skin_weights, num_buf)
    write(io, ",\"bones\":[")
    bone_worlds = IdDict{AbstractObject3D,Mat4{Float64}}()
    for (i, bone) in enumerate(obj.skeleton.bones)
        i == 1 || write(io, ',')
        _web_write_bone_json(io, bone, num_buf, bone_worlds)
    end
    write(io, "],\"bindInverses\":[")
    for i in eachindex(obj.skeleton.bones)
        i == 1 || write(io, ',')
        _js_write_mat(io, obj.skeleton.bind_inverses[i], num_buf)
    end
    write(io, "]}")
    return nothing
end

function _web_skin_json(obj, geo::BufferGeometry)
    obj isa SkinnedMesh || return "\"skin\":null"
    io = IOBuffer(sizehint=_web_skin_json_sizehint(obj, geo))
    _web_write_skin_json(io, obj, geo, _web_num_buffer())
    return String(take!(io))
end

_web_material_vertex_colors(mat) =
    hasproperty(mat, :vertex_colors) && Bool(getproperty(mat, :vertex_colors))

function _web_write_color_json(io::IO, geo::BufferGeometry, use_vertex_colors::Bool,
                               num_buf::Vector{UInt8})
    attr = use_vertex_colors ? _geometry_attribute_for_components(geo, :color, 3) : nothing
    if attr !== nothing
        _js_write_attribute_components_array(io, attr.data, attr.item_size, 3,
                                             geo.n_vertices, num_buf)
        return nothing
    end
    write(io, "null")
    return nothing
end

function _web_color_json(geo::BufferGeometry, use_vertex_colors::Bool)
    has_colors = use_vertex_colors && _geometry_attribute_for_components(geo, :color, 3) !== nothing
    io = IOBuffer(sizehint=has_colors ? _web_num_array_sizehint(3 * geo.n_vertices) : 8)
    _web_write_color_json(io, geo, use_vertex_colors, _web_num_buffer())
    return String(take!(io))
end

function _web_write_line_distance_json(io::IO, geo::BufferGeometry, num_buf::Vector{UInt8})
    attr = _geometry_attribute_for_components(geo, :lineDistance, 1)
    if attr !== nothing
        _js_write_attribute_components_array(io, attr.data, attr.item_size, 1,
                                             geo.n_vertices, num_buf)
        return nothing
    end
    write(io, "null")
    return nothing
end

function _web_draw_range_values(geo::BufferGeometry)
    total = _draw_entry_count(geo)
    entries = _draw_entry_range(geo)
    return (clamp(first(entries) - 1, 0, total), length(entries))
end

function _web_geo_object_sizehint(geo::BufferGeometry, position_float_count::Integer;
                                  use_vertex_colors::Bool=true)
    n_float = position_float_count
    n_float = _web_sizehint_add(n_float, length(geo.positions))
    n_float = _web_sizehint_add(n_float, _web_sizehint_mul(2, geo.n_vertices))
    _geometry_attribute_for_components(geo, :tangent, 4) !== nothing &&
        (n_float = _web_sizehint_add(n_float, _web_sizehint_mul(4, geo.n_vertices)))
    _geometry_attribute_for_components(geo, :uv2, 2) !== nothing &&
        (n_float = _web_sizehint_add(n_float, _web_sizehint_mul(2, geo.n_vertices)))
    use_vertex_colors && _geometry_attribute_for_components(geo, :color, 3) !== nothing &&
        (n_float = _web_sizehint_add(n_float, _web_sizehint_mul(3, geo.n_vertices)))
    _geometry_attribute_for_components(geo, :lineDistance, 1) !== nothing &&
        (n_float = _web_sizehint_add(n_float, geo.n_vertices))
    indices = isempty(geo.indices) ? (1:geo.n_vertices) : geo.indices
    hint = 512
    hint = _web_sizehint_add(hint, _web_sizehint_mul(10, n_float))
    hint = _web_sizehint_add(hint, _web_sizehint_mul(8, length(indices)))
    return min(_WEB_JSON_ARRAY_SIZEHINT_LIMIT, hint)
end

_web_position_component_count(positions::AbstractVector{<:Real}) = length(positions)
_web_position_component_count(positions::AbstractVector{<:Vec3}) = 3 * length(positions)

function _web_geo_object_sizehint(geo::BufferGeometry, positions::AbstractVector;
                                  use_vertex_colors::Bool=true)
    return _web_geo_object_sizehint(geo, _web_position_component_count(positions);
                                    use_vertex_colors=use_vertex_colors)
end

function _web_write_positions_json(io::IO, positions::AbstractVector{<:Real},
                                   num_buf::Vector{UInt8})
    _js_write_array(io, positions, num_buf)
    return nothing
end

function _web_write_positions_json(io::IO, positions::AbstractVector{<:Vec3},
                                   num_buf::Vector{UInt8})
    _js_write_vec3_components_array(io, positions, num_buf)
    return nothing
end

function _web_write_uv_json(io::IO, geo::BufferGeometry, num_buf::Vector{UInt8})
    if length(geo.uvs) == 2 * geo.n_vertices
        _js_write_array(io, geo.uvs, num_buf)
    else
        _js_write_repeated_array(io, 0.0, 2 * geo.n_vertices, num_buf)
    end
    return nothing
end

function _web_write_uv2_json(io::IO, geo::BufferGeometry, num_buf::Vector{UInt8})
    attr = _geometry_attribute_for_components(geo, :uv2, 2)
    if attr !== nothing
        _js_write_attribute_components_array(io, attr.data, attr.item_size, 2,
                                             geo.n_vertices, num_buf)
        return nothing
    end
    write(io, "null")
    return nothing
end

function _web_write_geo_object(io::IO, geo::BufferGeometry,
                               positions::AbstractVector=geo.positions;
                               use_vertex_colors::Bool=true,
                               num_buf::Vector{UInt8}=_web_num_buffer())
    write(io, "\"positions\":")
    _web_write_positions_json(io, positions, num_buf)
    write(io, ",\"normals\":")
    if length(geo.normals) == length(geo.positions)
        _js_write_array(io, geo.normals, num_buf)
    else
        _js_write_repeated_array(io, 0.0, length(geo.positions), num_buf)
    end
    write(io, ",\"tangents\":")
    has_tangents = _web_write_tangent_json(io, geo, num_buf)
    write(io, ",\"hasTangents\":")
    write(io, has_tangents ? "true" : "false")
    write(io, ",\"uvs\":")
    _web_write_uv_json(io, geo, num_buf)
    write(io, ",\"uv2s\":")
    _web_write_uv2_json(io, geo, num_buf)
    write(io, ",\"colors\":")
    _web_write_color_json(io, geo, use_vertex_colors, num_buf)
    write(io, ",\"lineDistances\":")
    _web_write_line_distance_json(io, geo, num_buf)
    indices = isempty(geo.indices) ? (1:geo.n_vertices) : geo.indices
    draw_start, draw_count = _web_draw_range_values(geo)
    write(io, ",\"indices\":")
    _js_write_index_array_zero_based(io, indices, num_buf)
    write(io, ",\"drawStart\":")
    _web_print_int(io, draw_start)
    write(io, ",\"drawCount\":")
    _web_print_int(io, draw_count)
    return nothing
end

function _validate_web_triangle_geometry(geo::BufferGeometry)
    if isempty(geo.indices)
        _validate_geometry_vertices(geo, "WebGL export")
        _validate_geometry_face_count(geo, "WebGL export")
        geo.n_vertices >= 3 * geo.n_faces ||
            throw(ArgumentError(
                "WebGL export vertices length must cover n_faces"))
        return nothing
    end
    return _validate_triangle_geometry_indices(geo, "WebGL export")
end

function _web_geo_object(geo::BufferGeometry, positions::AbstractVector=geo.positions;
                         use_vertex_colors::Bool=true)
    io = IOBuffer(sizehint=_web_geo_object_sizehint(geo, positions;
                                                    use_vertex_colors=use_vertex_colors))
    _web_write_geo_object(io, geo, positions; use_vertex_colors=use_vertex_colors)
    return String(take!(io))
end

function _web_write_visibility_state(io::IO, id::Int, visible::Bool)
    write(io, "{\"id\":")
    _web_print_int(io, id)
    write(io, ",\"visible\":")
    write(io, visible ? "true" : "false")
    write(io, '}')
    return nothing
end

function _web_write_visibility_states_json(io::IO, ids::AbstractVector{Int},
                                           values::AbstractVector{Bool};
                                           extra_id::Int=0,
                                           extra_value::Bool=false)
    write(io, '[')
    first = true
    for (id, visible) in zip(ids, values)
        first ? (first = false) : write(io, ',')
        _web_write_visibility_state(io, id, visible)
    end
    if extra_id != 0
        first || write(io, ',')
        _web_write_visibility_state(io, extra_id, extra_value)
    end
    write(io, ']')
    return nothing
end

function _web_visibility_states_json(ids::AbstractVector{Int}, values::AbstractVector{Bool};
                                     extra_id::Int=0, extra_value::Bool=false)
    io = IOBuffer()
    _web_write_visibility_states_json(io, ids, values; extra_id=extra_id,
                                      extra_value=extra_value)
    return String(take!(io))
end

function _web_write_morph_target_ids_json(io::IO, ids::AbstractVector{Int}, own_id::Int,
                                          num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    own_seen = false
    if length(ids) <= 32
        for (i, id) in pairs(ids)
            duplicate = false
            for (j, prev_id) in pairs(ids)
                j == i && break
                if prev_id == id
                    duplicate = true
                    break
                end
            end
            duplicate && continue
            first ? (first = false) : write(io, ',')
            _js_write_num(io, id, num_buf)
            own_seen |= id == own_id
        end
    else
        seen = Set{Int}()
        sizehint!(seen, length(ids) + 1)
        for id in ids
            id in seen && continue
            push!(seen, id)
            first ? (first = false) : write(io, ',')
            _js_write_num(io, id, num_buf)
            own_seen |= id == own_id
        end
    end
    if !own_seen
        first || write(io, ',')
        _js_write_num(io, own_id, num_buf)
    end
    write(io, ']')
    return nothing
end

function _web_write_morph_target_ids_json(io::IO, ids::AbstractVector{Int}, own_id::Int)
    return _web_write_morph_target_ids_json(io, ids, own_id, _web_num_buffer())
end

function _web_morph_target_ids_json(ids::AbstractVector{Int}, own_id::Int)
    io = IOBuffer()
    _web_write_morph_target_ids_json(io, ids, own_id, _web_num_buffer())
    return String(take!(io))
end

function _web_material_type(mat)
    mat isa MeshBasicMaterial && return "basic"
    mat isa MeshNormalMaterial && return "normal"
    mat isa MeshDepthMaterial && return "depth"
    mat isa MeshToonMaterial && return "toon"
    mat isa MeshMatcapMaterial && return "matcap"
    mat isa ShadowMaterial && return "shadow"
    mat isa MeshDistanceMaterial && return "distance"
    mat isa MeshLambertMaterial && return "lambert"
    mat isa MeshPhongMaterial && return "phong"
    mat isa ShaderMaterial && return "shader"
    return "lit"
end

function _web_transform_node_json_sizehint(obj::AbstractObject3D)
    base = 1024 + length(String(getproperty(obj, :name)))
    return obj isa LOD ? _web_sizehint_add(base, _web_sizehint_mul(128, length(obj.levels))) : base
end

function _web_write_lod_path_json(io::IO, path, num_buf::Vector{UInt8})
    write(io, ",\"lodPath\":[")
    for (index, membership) in enumerate(path)
        index == 1 || write(io, ',')
        _js_write_array(io, membership, num_buf)
    end
    write(io, ']')
    return nothing
end

function _web_write_transform_node_json(io::IO, obj::AbstractObject3D,
                                        world::Mat4, parent_world::Mat4,
                                        num_buf::Vector{UInt8};
                                        lod_path=_WEB_EMPTY_LOD_PATH,
                                        visibility_target_ids=_WEB_EMPTY_INTS,
                                        visibility_values=_WEB_EMPTY_BOOLS,
                                        visibility_extra_value::Bool=is_visible(obj))
    obj isa LOD && _validate_lod_levels(obj, "WebGL export LOD")
    rot = get_rotation(obj)
    parent = get_parent(obj)
    parent_id = parent === nothing ? 0 : parent.id
    write(io, "{\"id\":")
    _js_write_int(io, obj.id, num_buf)
    write(io, ",\"name\":")
    _js_write_str(io, getproperty(obj, :name))
    write(io, ",\"parentId\":")
    _js_write_int(io, parent_id, num_buf)
    write(io, ",\"matrix\":")
    _js_write_mat(io, world, num_buf)
    write(io, ",\"parentMatrix\":")
    _js_write_mat(io, parent_world, num_buf)
    write(io, ",\"basePosition\":")
    _js_write_vec(io, _web_base_position(obj), num_buf)
    write(io, ",\"baseEuler\":")
    _js_write_vec(io, Vec3(rot.x, rot.y, rot.z), num_buf)
    write(io, ",\"baseEulerOrder\":")
    _js_write_str(io, String(rot.order))
    write(io, ",\"baseScale\":")
    _js_write_vec(io, get_scale(obj), num_buf)
    write(io, ",\"baseQuaternion\":")
    _js_write_quat(io, quat_from_euler(rot.x, rot.y, rot.z; order=rot.order), num_buf)
    if obj isa LOD
        write(io, ",\"lodAutoUpdate\":", obj.auto_update ? "true" : "false")
        write(io, ",\"lodInitialLevel\":")
        _web_print_int(io, obj._manual_level)
        _web_write_lod_path_json(io, lod_path, num_buf)
        write(io, ",\"visibilityStates\":")
        _web_write_visibility_states_json(io, visibility_target_ids, visibility_values;
                                          extra_id=obj.id, extra_value=visibility_extra_value)
        write(io, ",\"lodLevels\":[")
        for (index, level) in enumerate(obj.levels)
            index == 1 || write(io, ',')
            write(io, "{\"object\":")
            _web_print_int(io, level.object.id)
            write(io, ",\"distance\":")
            _js_write_num(io, level.distance, num_buf)
            write(io, ",\"hysteresis\":")
            _js_write_num(io, level.hysteresis, num_buf)
            write(io, '}')
        end
        write(io, ']')
    end
    write(io, '}')
    return nothing
end

function _web_write_transform_node_json(io::IO, obj::AbstractObject3D,
                                        num_buf::Vector{UInt8})
    parent = get_parent(obj)
    parent_world = parent === nothing ? Mat4() : compute_world_matrix(parent)
    _web_write_transform_node_json(io, obj, compute_world_matrix(obj), parent_world, num_buf)
    return nothing
end

function _web_transform_node_json(obj::AbstractObject3D, world::Mat4,
                                   parent_world::Mat4, num_buf::Vector{UInt8}; kwargs...)
    io = IOBuffer(sizehint=_web_transform_node_json_sizehint(obj))
    _web_write_transform_node_json(io, obj, world, parent_world, num_buf; kwargs...)
    return String(take!(io))
end

function _web_transform_node_json(obj::AbstractObject3D)
    io = IOBuffer(sizehint=_web_transform_node_json_sizehint(obj))
    _web_write_transform_node_json(io, obj, _web_num_buffer())
    return String(take!(io))
end

function _web_is_drawable(obj::AbstractObject3D)
    return obj isa Mesh || obj isa SkinnedMesh || obj isa InstancedMesh ||
           obj isa PointsObject || obj isa LineObject || obj isa LineLoop ||
           obj isa LineSegments || obj isa Sprite
end

function _web_collect_transform_nodes(root::AbstractObject3D,
                                      force_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                      camera=nothing)
    out = String[]
    _web_for_each_transform_node(root, force_ids, camera) do obj, world, parent_world, num_buf, context
        push!(out, _web_transform_node_json(obj, world, parent_world, num_buf; context...))
    end
    return out
end

function _web_for_each_transform_node(f, root::AbstractObject3D, force_ids::Set{Int}, camera=nothing)
    forced_subtree_ids = Set{Int}()
    function collect_forced_subtrees!(obj::AbstractObject3D)
        forced = obj.id in force_ids
        for child in get_children(obj)
            forced |= collect_forced_subtrees!(child)
        end
        forced && push!(forced_subtree_ids, obj.id)
        return forced
    end
    collect_forced_subtrees!(root)
    num_buf = _web_num_buffer()
    emitted_ids = Set{Int}()
    skeletons = Skeleton[]
    lod_path = Tuple{Int,Int}[]
    ancestor_ids = Int[]
    ancestor_visibility = Bool[]
    function visit(obj::AbstractObject3D, parent_world::Mat4, managed_visibility::Bool=false,
                   ancestor_forced::Bool=false)
        visible = managed_visibility || is_visible(obj)
        forced = ancestor_forced || obj.id in force_ids
        # Descendants of animated (forced) nodes are emitted too: the runtime
        # toggles them through ancestor visibility tracks, and exported lights
        # under such ancestors require their transform nodes to exist.
        (visible || forced || obj.id in forced_subtree_ids) || return
        world = parent_world * compute_local_matrix(obj)
        # A nested scene connects its children to animated ancestors, even
        # when no track targets the scene itself.
        if (!(obj isa Scene) || get_parent(obj) !== nothing || obj.id in force_ids) &&
           !_web_is_drawable(obj)
            context = (lod_path=lod_path, visibility_target_ids=ancestor_ids,
                       visibility_values=ancestor_visibility, visibility_extra_value=visible)
            f(obj, world, parent_world, num_buf, context)
            push!(emitted_ids, obj.id)
        elseif obj isa SkinnedMesh && !isempty(force_ids)
            push!(skeletons, obj.skeleton)
        end
        push!(ancestor_ids, obj.id)
        push!(ancestor_visibility, visible)
        if obj isa LOD
            _validate_lod_levels(obj, "WebGL export LOD")
            level_ids = Set{Int}()
            for level in obj.levels
                child = level.object
                child.id in level_ids && continue
                push!(level_ids, child.id)
                obj.auto_update && push!(lod_path, (obj.id, child.id))
                visit(child, world, obj.auto_update, forced)
                obj.auto_update && pop!(lod_path)
            end
            for child in get_children(obj)
                child.id in level_ids || visit(child, world, false, forced)
            end
        else
            for child in get_children(obj)
                visit(child, world, false, forced)
            end
        end
        pop!(ancestor_ids)
        pop!(ancestor_visibility)
    end
    visit(root, _render_parent_world(root))
    # Active cameras can live outside the rendered scene. Include their complete
    # ancestry, and the render root's ancestry, so animation keeps local poses local.
    function append_ancestry(object::AbstractObject3D)
        chain = AbstractObject3D[]
        node = object
        while node !== nothing
            push!(chain, node)
            node = get_parent(node)
        end
        # Carry the world matrix down the chain. Recomputing each node and
        # its parent from the root would walk a deep camera rig quadratically.
        parent_world = Mat4()
        for node in Iterators.reverse(chain)
            local_matrix = compute_local_matrix(node)
            world = get_parent(node) === nothing ? local_matrix : parent_world * local_matrix
            if !(node.id in emitted_ids)
                f(node, world, parent_world, num_buf, (;))
                push!(emitted_ids, node.id)
            end
            parent_world = world
        end
    end
    root_parent = get_parent(root)
    root_parent === nothing || append_ancestry(root_parent)
    function append_camera(cam)
        cam === nothing && return
        if cam isa ArrayCamera
            for child in cam.cameras
                append_camera(child)
            end
        else
            append_ancestry(cam)
        end
    end
    append_camera(camera)
    # A rig can live outside the scene or below an invisible group. Its bone
    # records carry their direct parent matrix, but animation needs the whole
    # chain of local transforms, including joints omitted from the skeleton.
    if !isempty(skeletons)
        worlds = IdDict{AbstractObject3D,Mat4{Float64}}()
        for skeleton in skeletons, bone in skeleton.bones
            node = get_parent(bone)
            while node !== nothing && !(node.id in emitted_ids)
                world = _web_memo_world_matrix!(worlds, node)
                parent = get_parent(node)
                parent_world = parent === nothing ? Mat4() : worlds[parent]
                f(node, world, parent_world, num_buf, (;))
                push!(emitted_ids, node.id)
                node = parent
            end
        end
    end
    return nothing
end

function _web_drawable_json_sizehint(obj, geo::BufferGeometry,
                                     position_float_count::Integer)
    hint = _web_sizehint_add(8192, _web_geo_object_sizehint(geo, position_float_count))
    if hasproperty(obj, :morph_target_influences)
        target_count, normal_count, tangent_count = _web_morph_target_counts(obj, geo)
        has_morph_channels = target_count > 0 || normal_count > 0 || tangent_count > 0
        hint = _web_sizehint_add(hint,
                                 _web_morph_targets_sizehint(obj, geo, target_count,
                                                             normal_count, tangent_count,
                                                             has_morph_channels))
    else
        hint = _web_sizehint_add(hint, 64)
    end
    hint = _web_sizehint_add(hint, obj isa SkinnedMesh ? _web_skin_json_sizehint(obj, geo) : 64)
    return min(_WEB_JSON_ARRAY_SIZEHINT_LIMIT, hint)
end

function _web_drawable_json_sizehint(obj, geo::BufferGeometry,
                                     positions::AbstractVector)
    return _web_drawable_json_sizehint(obj, geo, _web_position_component_count(positions))
end

function _web_write_drawable_json(io::IO, obj, world::Mat4, num_buf::Vector{UInt8};
                                  matrix=nothing, mode::String="triangles",
                                  wireframe::Bool=false,
                                  transform_obj::AbstractObject3D=obj,
                                  color_override::Union{Nothing,Color3}=nothing,
                                  instance_matrix=nothing,
                                  instance_matrices::AbstractVector{<:Mat4}=_WEB_EMPTY_MAT4S,
                                  instance_colors::AbstractVector{<:Color3}=_WEB_EMPTY_COLOR3S,
                                  morph_target_ids::AbstractVector{Int}=_WEB_EMPTY_INTS,
                                  visibility_target_ids::AbstractVector{Int}=_WEB_EMPTY_INTS,
                                  visibility_values::AbstractVector{Bool}=_WEB_EMPTY_BOOLS,
                                  visibility_extra_id::Int=0,
                                  visibility_extra_value::Bool=false,
                                  lod_path::AbstractVector{Tuple{Int,Int}}=_WEB_EMPTY_LOD_PATH,
                                  sprite_center::Vec2{Float64}=Vec2(0.5, 0.5),
                                  sprite_rotation::Real=0.0,
                                  sprite_size_attenuation::Bool=true,
                                  parent_world=nothing,
                                  positions_override=nothing,
                                  texture_registry::Union{Nothing,_WebTextureRegistry}=nothing,
                                  env_texture_registry::Union{Nothing,_WebCubeTextureRegistry}=nothing)
    geo = !wireframe ? obj.geometry :
        _wireframe_shaded(obj.material) ? _web_shaded_wireframe_geometry(obj.geometry) :
        _web_wireframe_geometry(obj.geometry)
    mat = obj.material
    mat isa ShaderMaterial && _web_validate_shader_material(mat, mode, wireframe)
    # The CPU renderers draw ShadowMaterial and MeshDistanceMaterial only on
    # meshes, skinned meshes and triangle instanced meshes.
    mat isa Union{ShadowMaterial,MeshDistanceMaterial} &&
        (mode != "triangles" || wireframe || !_fragment_material_drawable(obj) ||
         !_fragment_material_drawable(transform_obj)) &&
        _throw_fragment_material_object(mat,
            _fragment_material_drawable(transform_obj) ? obj : transform_obj)
    # Validate before writing so positional constructors cannot cause a partial
    # JSON object when they bypass the keyword-constructor checks.
    hasproperty(mat, :side) && _validated_material_side(getproperty(mat, :side))
    _web_material_opacity(mat)
    _web_material_alpha_test(mat)
    _web_material_clipping_planes(mat)
    _web_material_metalness(mat)
    _web_material_roughness(mat)
    _validate_material_parameters(mat)
    _web_material_size(mat)
    _web_material_linewidth(mat)
    _validate_depth_material(mat)
    # A wireframe keeps its mesh material's blending (three.js draws the same
    # material as lines; the CPU wireframe pass also tests the mesh material).
    transparent = _web_material_transparent(mat)
    premultiply_shader = mode != "sprite" && _shader_premultiplies(mat)
    blend_material = mat
    # A lit or MeshNormalMaterial wireframe is drawn by the mesh program as GL lines
    # (`_wireframe_shaded`), without its texture or environment maps as `render!` draws it.
    shaded_wire = wireframe && _wireframe_shaded(mat)
    wireframe && !shaded_wire && (mat = _web_wireframe_material(mat))
    if mode == "triangles" || mode == "sprite"
        _validate_web_triangle_geometry(geo)
    elseif mode == "lines" || mode == "line_strip" || mode == "line_loop" ||
           mode == "points"
        _validate_indexed_geometry(geo, "WebGL export")
    else
        throw(ArgumentError("WebGL export draw mode is unsupported: $mode"))
    end
    obj isa SkinnedMesh && _validate_skinned_mesh(obj, "WebGL export")
    morph_counts = hasproperty(obj, :morph_target_influences) ?
        _web_morph_target_counts(obj, geo) : nothing
    m = matrix === nothing ? world : matrix
    rot = get_rotation(transform_obj)
    parent = get_parent(transform_obj)
    parent_id = parent === nothing ? 0 : parent.id
    parent_matrix = if matrix === nothing
        parent_world === nothing ? (parent === nothing ? Mat4() : compute_world_matrix(parent)) :
        parent_world
    else
        Mat4()
    end
    positions = positions_override === nothing ? _web_positions(obj, geo) : positions_override
    displacement = nothing
    if _material_displacement_active(blend_material)
        # The displacement is baked into the exported positions, which the
        # viewer's colour and shadow passes both draw, as three.js's colour and
        # shadow-depth vertex shaders both displace. displacementmap_vertex
        # runs after morphing and skinning, so a posed mesh exports the height
        # of each vertex and the viewer displaces the posed vertices. Instances
        # share the displaced positions.
        if _web_posed_displacement(obj)
            displacement = _displacement_heights(geo, blend_material)
        else
            positions = _displaced_geometry(geo, blend_material).positions
        end
    end
    # alphahash_fragment.glsl.js hashes vPosition, the undeformed `position`
    # attribute (begin_vertex.glsl.js); the CPU renderers only see posed
    # positions, so both reject posed alpha-hashed meshes alike.
    if _material_alpha_hash(blend_material)
        (obj isa SkinnedMesh || !isempty(instance_matrices) || instance_matrix !== nothing ||
         _material_displacement_active(blend_material) ||
         (hasproperty(obj, :morph_target_influences) &&
          _has_active_morph_influences(getproperty(obj, :morph_target_influences)))) &&
            throw(ArgumentError("alpha_hash is supported only on unskinned, unmorphed, undisplaced, non-instanced meshes"))
    end
    use_vertex_colors = shaded_wire ? _web_material_vertex_colors(mat) :
        !wireframe && (mode != "triangles" || _web_material_vertex_colors(mat))
    write(io, "{\"id\":")
    _web_print_int(io, transform_obj.id)
    write(io, ",\"name\":")
    _js_write_str(io, getproperty(obj, :name))
    write(io, ",\"mode\":")
    _js_write_str(io, shaded_wire ? "triangles" : mode)
    shaded_wire && write(io, ",\"wireframe\":true")
    write(io, ",\"visible\":")
    effective_visible = visibility_extra_id == transform_obj.id ? visibility_extra_value : is_visible(obj)
    write(io, effective_visible ? "true" : "false")
    _web_write_layer_mask(io, transform_obj, num_buf)
    _web_write_render_order(io, transform_obj, num_buf)
    if displacement !== nothing
        write(io, ",\"displacement\":")
        _js_write_array(io, displacement, num_buf)
    end
    mat isa ShaderMaterial && _web_write_shader_json(io, mat, geo, num_buf, texture_registry)
    write(io, ",\"castShadow\":")
    write(io, object_casts_shadow(obj) ? "true" : "false")
    write(io, ",\"receiveShadow\":")
    write(io, object_receives_shadow(obj) ? "true" : "false")
    # A mesh's flat_shading override; the browser has no renderer-wide shading default, so
    # `nothing` draws smooth like a three.js material with flatShading = false.
    mode == "triangles" && hasproperty(obj, :flat_shading) &&
        getproperty(obj, :flat_shading) === true && write(io, ",\"flatShading\":true")
    write(io, ",\"visibilityStates\":")
    if isempty(visibility_target_ids)
        id = visibility_extra_id == 0 ? obj.id : visibility_extra_id
        visible = visibility_extra_id == 0 ? is_visible(obj) : visibility_extra_value
        write(io, '[')
        _web_write_visibility_state(io, id, visible)
        write(io, ']')
    else
        _web_write_visibility_states_json(io, visibility_target_ids, visibility_values;
                                          extra_id=visibility_extra_id,
                                          extra_value=visibility_extra_value)
    end
    _web_write_lod_path_json(io, lod_path, num_buf)
    write(io, ",\"parentId\":")
    _web_print_int(io, parent_id)
    write(io, ",\"matrix\":")
    _js_write_mat(io, m, num_buf)
    write(io, ",\"parentMatrix\":")
    _js_write_mat(io, parent_matrix, num_buf)
    write(io, ",\"instanceMatrix\":")
    instance_matrix === nothing ? write(io, "null") : _js_write_mat(io, instance_matrix, num_buf)
    write(io, ",\"instanceMatrices\":")
    # An empty batch has zero instances; null denotes an ordinary single draw.
    instance_batch = transform_obj isa InstancedMesh && instance_matrix === nothing
    if isempty(instance_matrices) && !instance_batch
        write(io, "null")
    else
        write(io, '[')
        for (i, im) in enumerate(instance_matrices)
            i == 1 || write(io, ',')
            _js_write_mat(io, im, num_buf)
        end
        write(io, ']')
    end
    write(io, ",\"instanceColors\":")
    if isempty(instance_colors)
        write(io, "null")
    else
        write(io, '[')
        for (i, color) in enumerate(instance_colors)
            i == 1 || write(io, ',')
            _js_write_color(io, color, num_buf)
        end
        write(io, ']')
    end
    write(io, ",\"basePosition\":")
    _js_write_vec(io, _web_base_position(transform_obj), num_buf)
    write(io, ",\"baseEuler\":")
    _js_write_vec(io, Vec3(rot.x, rot.y, rot.z), num_buf)
    write(io, ",\"baseEulerOrder\":")
    _js_write_str(io, String(rot.order))
    write(io, ",\"baseScale\":")
    _js_write_vec(io, get_scale(transform_obj), num_buf)
    write(io, ",\"baseQuaternion\":")
    _js_write_quat(io, quat_from_euler(rot.x, rot.y, rot.z; order=rot.order), num_buf)
    write(io, ",\"materialType\":")
    _js_write_str(io, _web_material_type(mat))
    write(io, ",\"depthNear\":")
    _js_write_num(io, _web_material_depth_near(mat), num_buf)
    write(io, ",\"depthFar\":")
    _js_write_num(io, _web_material_depth_far(mat), num_buf)
    if mat isa MeshDistanceMaterial
        write(io, ",\"distanceRef\":")
        _js_write_vec(io, mat.reference_position, num_buf)
    end
    write(io, ",\"depthPacking\":")
    _js_write_str(io, _web_material_depth_packing(mat))
    write(io, ",\"depthPackingMode\":")
    _web_print_int(io, _web_material_depth_packing_id(mat))
    write(io, ",\"toonSteps\":")
    _js_write_num(io, _web_material_toon_steps(mat), num_buf)
    write(io, ",\"color\":")
    _js_write_color(io, color_override === nothing ? _web_material_color(mat) : color_override, num_buf)
    write(io, ",\"opacity\":")
    _js_write_num(io, _web_material_opacity(mat), num_buf)
    write(io, ",\"alphaTest\":")
    _js_write_num(io, _web_material_alpha_test(mat), num_buf)
    !shaded_wire && _material_alpha_hash(mat) && write(io, ",\"alphaHash\":true")
    write(io, ",\"transparent\":")
    write(io, transparent ? "true" : "false")
    _web_write_blending(io, blend_material, premultiply_shader, num_buf)
    write(io, ",\"side\":")
    _js_write_str(io, _web_material_side(mat))
    write(io, ",\"depthTest\":")
    write(io, _web_material_depth_test(mat) ? "true" : "false")
    write(io, ",\"depthWrite\":")
    write(io, _web_material_depth_write(mat) ? "true" : "false")
    _web_write_material_state(io, transform_obj isa Sprite ? transform_obj.material : blend_material,
                              num_buf)
    write(io, ",\"clippingPlanes\":[")
    for (i, plane) in enumerate(shaded_wire ? _NO_PLANES : _web_material_clipping_planes(mat))
        i == 1 || write(io, ',')
        _js_write_plane(io, plane, num_buf)
    end
    write(io, ']')
    write(io, ",\"pointSize\":")
    _js_write_num(io, _web_material_size(mat), num_buf)
    write(io, ",\"pointSizeAttenuation\":")
    write(io, _web_material_point_size_attenuation(mat) ? "true" : "false")
    write(io, ",\"linewidth\":")
    _js_write_num(io, _web_material_linewidth(mat), num_buf)
    write(io, ",\"lineDashed\":")
    write(io, _web_material_line_dashed(mat) ? "true" : "false")
    write(io, ",\"dashSize\":")
    _js_write_num(io, _web_material_dash_size(mat), num_buf)
    write(io, ",\"gapSize\":")
    _js_write_num(io, _web_material_gap_size(mat), num_buf)
    write(io, ",\"dashScale\":")
    _js_write_num(io, _web_material_dash_scale(mat), num_buf)
    write(io, ",\"spriteCenter\":")
    _js_write_vec(io, sprite_center, num_buf)
    write(io, ",\"spriteRotation\":")
    _js_write_num(io, sprite_rotation, num_buf)
    write(io, ",\"spriteSizeAttenuation\":")
    write(io, sprite_size_attenuation ? "true" : "false")
    write(io, ",\"texture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"alphaTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_alpha_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"emissiveTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_emissive_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"aoTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_ao_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"lightTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_light_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"roughnessTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_roughness_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"metalnessTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_metalness_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"normalTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_normal_slot_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"normalScale\":")
    _js_write_normal_scale(io, _web_material_normal_scale(mat), num_buf)
    write(io, ",\"matcapTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_matcap_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"gradientTexture\":")
    _web_write_texture_or_ref_json(io, _web_material_gradient_texture(mat), num_buf,
                                   texture_registry)
    write(io, ",\"clearcoatTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_clearcoat_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"clearcoatRoughnessTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_clearcoat_roughness_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"clearcoatNormalTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_clearcoat_normal_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"clearcoatNormalScale\":")
    _js_write_normal_scale(io, _web_material_clearcoat_normal_scale(mat), num_buf)
    write(io, ",\"transmissionTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_transmission_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"thicknessTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_thickness_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"sheenColorTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_sheen_color_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"sheenRoughnessTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_sheen_roughness_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"iridescenceTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_iridescence_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"iridescenceThicknessTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_iridescence_thickness_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"specularIntensityTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_specular_intensity_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"specularColorTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_specular_color_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"anisotropyTexture\":")
    _web_write_texture_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_anisotropy_texture(mat)), num_buf,
                                   texture_registry)
    write(io, ",\"envTexture\":")
    _web_write_env_or_ref_json(io, _web_edge_texture(shaded_wire, _web_material_env_texture(mat)), num_buf,
                               env_texture_registry)
    if !shaded_wire && hasproperty(mat, :envmap) && getproperty(mat, :envmap) isa _RotatedEnvironmentMap
        # three.js envMapRotation (WebGLMaterials.js:245): the transpose of the
        # rotation, column-major as uniformMatrix3fv reads it (the rows of R).
        r = getproperty(mat, :envmap).rotation
        write(io, ",\"envRotation\":")
        _js_write_array(io, (r[1], r[4], r[7], r[2], r[5], r[8], r[3], r[6], r[9]), num_buf)
    end
    irradiance = shaded_wire ? nothing : _web_material_irradiance(mat)
    if irradiance !== nothing
        # Lambert/Phong under scene.environment: the PMREM atlas, CUBEUV_MAX_MIP,
        # envMapIntensity and envMapRotation (transposed, column-major).
        write(io, ",\"envIrradianceTexture\":")
        _web_write_texture_or_ref_json(io, _cube_uv_texture(irradiance.map), num_buf,
                                       texture_registry)
        write(io, ",\"envIrradiance\":{\"intensity\":")
        _js_write_num(io, irradiance.intensity, num_buf)
        write(io, ",\"maxMip\":")
        _web_print_int(io, irradiance.map.lod_max)
        r = irradiance.rotation
        write(io, ",\"rotation\":")
        _js_write_array(io, (r[1], r[4], r[7], r[2], r[5], r[8], r[3], r[6], r[9]), num_buf)
        write(io, '}')
    end
    write(io, ",\"emissive\":")
    _js_write_color(io, _web_material_emissive_color(mat), num_buf)
    write(io, ",\"emissiveIntensity\":")
    _js_write_num(io, _web_material_emissive_intensity(mat), num_buf)
    write(io, ",\"aoIntensity\":")
    _js_write_num(io, _web_material_ao_intensity(mat), num_buf)
    write(io, ",\"lightMapIntensity\":")
    _js_write_num(io, _web_material_light_intensity(mat), num_buf)
    write(io, ",\"roughness\":")
    _js_write_num(io, _web_material_roughness(mat), num_buf)
    write(io, ",\"metalness\":")
    _js_write_num(io, _web_material_metalness(mat), num_buf)
    write(io, ",\"envMapIntensity\":")
    _js_write_num(io, _web_material_env_intensity(mat), num_buf)
    env_rotation = _web_material_env_map_rotation(mat)
    if env_rotation !== nothing
        write(io, ",\"envMapRotation\":[")
        for (i, value) in enumerate(env_rotation)
            i == 1 || write(io, ',')
            _js_write_num(io, value, num_buf)
        end
        write(io, ']')
    end
    if !shaded_wire && _material_bump_active(mat)
        write(io, ",\"bumpScale\":")
        _js_write_num(io, mat.bump_scale, num_buf)
    end
    env_combine = shaded_wire ? 0 : _web_material_env_combine(mat)
    if env_combine != 0
        _validate_classic_env_fields(mat)
        write(io, ",\"envCombine\":")
        _web_print_int(io, env_combine)
        write(io, ",\"reflectivity\":")
        _js_write_num(io, mat.reflectivity, num_buf)
        write(io, ",\"refractionRatio\":")
        _js_write_num(io, mat.refraction_ratio, num_buf)
        write(io, ",\"envRefraction\":")
        write(io, mat.envmap_mode === :refraction ? "true" : "false")
    end
    write(io, ",\"clearcoat\":")
    _js_write_num(io, _web_material_clearcoat(mat), num_buf)
    write(io, ",\"clearcoatRoughness\":")
    _js_write_num(io, _web_material_clearcoat_roughness(mat), num_buf)
    write(io, ",\"transmission\":")
    _js_write_num(io, _web_material_transmission(mat), num_buf)
    write(io, ",\"thickness\":")
    _js_write_num(io, _web_material_thickness(mat), num_buf)
    write(io, ",\"attenuationDistance\":")
    _js_write_num(io, _web_material_attenuation_distance(mat), num_buf)
    write(io, ",\"attenuationColor\":")
    _js_write_color(io, _web_material_attenuation_color(mat), num_buf)
    write(io, ",\"ior\":")
    _js_write_num(io, _web_material_ior(mat), num_buf)
    write(io, ",\"sheen\":")
    _js_write_num(io, _web_material_sheen(mat), num_buf)
    write(io, ",\"sheenColor\":")
    _js_write_color(io, _web_material_sheen_color(mat), num_buf)
    write(io, ",\"sheenRoughness\":")
    _js_write_num(io, _web_material_sheen_roughness(mat), num_buf)
    write(io, ",\"iridescence\":")
    _js_write_num(io, _web_material_iridescence(mat), num_buf)
    write(io, ",\"iridescenceIor\":")
    _js_write_num(io, _web_material_iridescence_ior(mat), num_buf)
    write(io, ",\"iridescenceThickness\":")
    _js_write_num(io, _web_material_iridescence_thickness(mat), num_buf)
    write(io, ",\"iridescenceThicknessMinimum\":")
    _js_write_num(io, _web_material_iridescence_thickness_min(mat), num_buf)
    write(io, ",\"specularIntensity\":")
    _js_write_num(io, _web_material_specular_intensity(mat), num_buf)
    write(io, ",\"specularColor\":")
    _js_write_color(io, _web_material_specular_color(mat), num_buf)
    write(io, ",\"anisotropy\":")
    _js_write_num(io, _web_material_anisotropy(mat), num_buf)
    write(io, ",\"anisotropyRotation\":")
    _js_write_num(io, _web_material_anisotropy_rotation(mat), num_buf)
    write(io, ",\"dispersion\":")
    _js_write_num(io, _web_material_dispersion(mat), num_buf)
    write(io, ",\"shininess\":")
    _js_write_num(io, _web_material_shininess(mat), num_buf)
    write(io, ",\"glossiness\":")
    _js_write_num(io, _web_material_glossiness(mat), num_buf)
    write(io, ",\"glossinessPacked\":")
    write(io, _web_material_glossiness_packed(mat) ? "true" : "false")
    write(io, ",\"morphTargetIds\":")
    _web_write_morph_target_ids_json(io, morph_target_ids, transform_obj.id, num_buf)
    write(io, ',')
    _web_write_morph_targets_json_validated(io, obj, geo, num_buf, morph_counts)
    write(io, ',')
    _web_write_skin_json(io, obj, geo, num_buf)
    write(io, ',')
    _web_write_geo_object(io, geo, positions; use_vertex_colors=use_vertex_colors,
                          num_buf=num_buf)
    write(io, '}')
    return nothing
end

function _web_write_drawable_json(io::IO, obj, world::Mat4; kwargs...)
    return _web_write_drawable_json(io, obj, world, _web_num_buffer(); kwargs...)
end

function _web_drawable_json(obj, world::Mat4; kwargs...)
    geo = obj.geometry
    positions = _web_positions(obj, geo)
    io = IOBuffer(sizehint=_web_drawable_json_sizehint(obj, geo, positions))
    _web_write_drawable_json(io, obj, world, _web_num_buffer();
                             kwargs..., positions_override=positions)
    return String(take!(io))
end

function _web_animation_target_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        push!(ids, track.target.id)
    end
    return ids
end

_web_case_animation_target_ids(animations::AbstractVector{AnimationClip}) =
    isempty(animations) ? _WEB_EMPTY_ID_SET : _web_animation_target_ids(animations)

const WEB_STALE_SHADOW_LIGHT_TRACK_PROPERTIES = Set(("position", "target", "angle"))
const WEB_DYNAMIC_DIRECTIONAL_SHADOW_TRACK_PROPERTIES = Set(("position", "target"))
const WEB_DYNAMIC_SPOT_SHADOW_TRACK_PROPERTIES = Set(("position", "target", "angle"))
const WEB_DYNAMIC_POINT_SHADOW_TRACK_PROPERTIES = Set(("position", "distance"))
const WEB_SHADOW_DRAWABLE_TRACK_PROPERTIES = Set((
    "position", "scale", "quaternion", "rotation", "visible",
    "morph_target_influences", "morphTargetInfluences",
    "opacity", "transparent", "alphaTest", "alpha_test",
    "depthTest", "depth_test", "depthWrite", "depth_write",
))

function _web_shadow_track_root_name(track::AbstractKeyframeTrack)
    name = _web_track_property_name(track)
    split_at = findfirst(c -> c == '.' || c == '[', name)
    split_at === nothing && return name
    return name[firstindex(name):prevind(name, split_at)]
end

function _web_stale_shadow_light_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        target = track.target
        target isa Union{DirectionalLight,PointLight,SpotLight} || continue
        _web_shadow_track_root_name(track) in WEB_STALE_SHADOW_LIGHT_TRACK_PROPERTIES || continue
        push!(ids, target.id)
    end
    return ids
end

function _web_dynamic_directional_shadow_light_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        target = track.target
        target isa DirectionalLight || continue
        target.cast_shadow || continue
        property = _web_shadow_track_root_name(track)
        (property in WEB_DYNAMIC_DIRECTIONAL_SHADOW_TRACK_PROPERTIES ||
         (target.rotation_driven && property in ("rotation", "quaternion", "scale"))) || continue
        push!(ids, target.id)
    end
    return ids
end

function _web_dynamic_spot_shadow_light_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        target = track.target
        target isa SpotLight || continue
        target.cast_shadow || continue
        property = _web_shadow_track_root_name(track)
        (property in WEB_DYNAMIC_SPOT_SHADOW_TRACK_PROPERTIES ||
         (target.rotation_driven && property in ("rotation", "quaternion", "scale"))) || continue
        push!(ids, target.id)
    end
    return ids
end

function _web_dynamic_point_shadow_light_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        target = track.target
        target isa PointLight || continue
        target.cast_shadow || continue
        _web_shadow_track_root_name(track) in WEB_DYNAMIC_POINT_SHADOW_TRACK_PROPERTIES || continue
        push!(ids, target.id)
    end
    return ids
end

function _web_shadow_drawable_animation_target_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        _web_shadow_track_root_name(track) in WEB_SHADOW_DRAWABLE_TRACK_PROPERTIES || continue
        push!(ids, track.target.id)
    end
    return ids
end

function _web_object_or_ancestor_targeted(obj::AbstractObject3D, target_ids::Set{Int})
    current = obj
    while current !== nothing
        current.id in target_ids && return true
        current = get_parent(current)
    end
    return false
end

function _web_shadow_drawable_targeted(obj::AbstractObject3D, target_ids::Set{Int},
                                       checked::Set{Int}=Set{Int}())
    _web_object_or_ancestor_targeted(obj, target_ids) && return true
    obj isa SkinnedMesh || return false
    # A bone's world pose also changes when a non-joint ancestor moves.
    # Stop at previously checked branches so a joint chain is scanned once.
    for bone in obj.skeleton.bones
        node = bone
        while node !== nothing
            id = node.id
            id in target_ids && return true
            id in checked && break
            push!(checked, id)
            node = get_parent(node)
        end
    end
    return false
end

function _web_has_animated_shadow_drawable(scene::Scene,
                                           animations::AbstractVector{AnimationClip})
    target_ids = _web_shadow_drawable_animation_target_ids(animations)
    isempty(target_ids) && return false
    checked = Set{Int}()
    found = Ref(false)
    traverse(scene, obj -> begin
        found[] && return
        _web_is_drawable(obj) || return
        (object_casts_shadow(obj) || object_receives_shadow(obj)) || return
        _web_shadow_drawable_targeted(obj, target_ids, checked) || return
        found[] = true
    end)
    return found[]
end

function _web_stale_shadow_light_ids(scene::Scene, animations::AbstractVector{AnimationClip})
    ids = _web_stale_shadow_light_ids(animations)
    _web_has_animated_shadow_drawable(scene, animations) || return ids
    traverse(scene, obj -> begin
        obj isa Union{PointLight,SpotLight} || return
        obj.cast_shadow || return
        push!(ids, obj.id)
    end)
    return ids
end

function _web_parent_transform_target_ids(animations::AbstractVector{AnimationClip})
    ids = Set{Int}()
    for clip in animations, track in clip.tracks
        _web_shadow_track_root_name(track) in ("position", "rotation", "quaternion", "scale") || continue
        push!(ids, track.target.id)
    end
    return ids
end

function _web_dynamic_directional_shadow_light_ids(scene::Scene,
                                                   animations::AbstractVector{AnimationClip})
    ids = _web_dynamic_directional_shadow_light_ids(animations)
    animated_drawables = _web_has_animated_shadow_drawable(scene, animations)
    transform_ids = _web_parent_transform_target_ids(animations)
    traverse(scene, obj -> begin
        obj isa DirectionalLight || return
        obj.cast_shadow || return
        parent = get_parent(obj)
        (animated_drawables || (parent !== nothing &&
         _web_object_or_ancestor_targeted(parent, transform_ids))) || return
        push!(ids, obj.id)
    end)
    return ids
end

function _web_dynamic_spot_shadow_light_ids(scene::Scene,
                                            animations::AbstractVector{AnimationClip})
    ids = _web_dynamic_spot_shadow_light_ids(animations)
    animated_drawables = _web_has_animated_shadow_drawable(scene, animations)
    transform_ids = _web_parent_transform_target_ids(animations)
    traverse(scene, obj -> begin
        obj isa SpotLight || return
        obj.cast_shadow || return
        parent = get_parent(obj)
        (animated_drawables || (parent !== nothing &&
         _web_object_or_ancestor_targeted(parent, transform_ids))) || return
        push!(ids, obj.id)
    end)
    return ids
end

function _web_dynamic_point_shadow_light_ids(scene::Scene,
                                             animations::AbstractVector{AnimationClip})
    ids = _web_dynamic_point_shadow_light_ids(animations)
    animated_drawables = _web_has_animated_shadow_drawable(scene, animations)
    transform_ids = _web_parent_transform_target_ids(animations)
    traverse(scene, obj -> begin
        obj isa PointLight || return
        obj.cast_shadow || return
        parent = get_parent(obj)
        (animated_drawables || (parent !== nothing &&
         _web_object_or_ancestor_targeted(parent, transform_ids))) || return
        push!(ids, obj.id)
    end)
    return ids
end

@inline _web_edge_texture(shaded_wire::Bool, texture) = shaded_wire ? nothing : texture

function _web_wireframe_material(mat)
    return LineBasicMaterial(color=_web_material_color(mat),
                                  opacity=_web_material_opacity(mat),
                                  depth_test=_web_material_depth_test(mat),
                                  depth_write=_web_material_depth_write(mat),
                                  blending=material_blending(mat))
end

function _web_wireframe_geometry(geo::BufferGeometry)
    _validate_triangle_geometry_indices(geo, "WebGL wireframe")
    key_type = geo.n_vertices <= _EDGE_KEY32_MAX ? UInt64 : UInt128
    edges = _wireframe_edge_keys(geo, _draw_face_range(geo), key_type)
    indices = Vector{Int}(undef, 2length(edges))
    for (index, edge) in pairs(edges)
        indices[2index-1] = _edge_key_first(edge)
        indices[2index] = _edge_key_second(edge)
    end
    # Keep vertex identity so skin weights and every morph channel still match.
    # The selected triangle range is now represented by the edge index buffer.
    return BufferGeometry(geo.positions, geo.normals, geo.uvs, indices,
                          geo.n_vertices, 0, geo.attributes, NTuple{3,Int}[],
                          (1, length(indices)))
end

# The edge index three.js draws a wireframe with (WebGLGeometries.js:79-125): a-b, b-c and
# c-a of every drawn triangle in order, so an edge two triangles share is drawn twice, once
# each way. A shaded wireframe (`_wireframe_shaded`) runs the mesh program on these lines
# with depthFunc LEQUAL, so where coincident edges cover a pixel the last one drawn sets its
# colour; with vertex colours or lighting that varies along the edges, deduplicated edges
# would colour those pixels differently.
function _web_shaded_wireframe_geometry(geo::BufferGeometry)
    _validate_triangle_geometry_indices(geo, "WebGL wireframe")
    faces = _draw_face_range(geo)
    indices = Vector{Int}(undef, 6length(faces))
    k = 0
    for fi in faces
        i1, i2, i3 = get_face(geo, fi)
        indices[k + 1] = i1; indices[k + 2] = i2
        indices[k + 3] = i2; indices[k + 4] = i3
        indices[k + 5] = i3; indices[k + 6] = i1
        k += 6
    end
    # Keep vertex identity so skin weights and every morph channel still match.
    return BufferGeometry(geo.positions, geo.normals, geo.uvs, indices,
                          geo.n_vertices, 0, geo.attributes, NTuple{3,Int}[],
                          (1, length(indices)))
end

function _web_visit_drawables(emit::F, root::AbstractObject3D,
                              force_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                              camera_distance::Real=0.0) where {F}
    forced_subtree_ids = Set{Int}()
    function collect_forced_subtrees!(obj::AbstractObject3D)
        forced = obj.id in force_ids
        for child in get_children(obj)
            forced |= collect_forced_subtrees!(child)
        end
        forced && push!(forced_subtree_ids, obj.id)
        return forced
    end
    isempty(force_ids) || collect_forced_subtrees!(root)
    ancestor_ids = Int[]
    ancestor_visibility = Bool[]
    lod_path = Tuple{Int,Int}[]
    # three.js Scene.environment (WebGLRenderer.js:2205-2210, :2736-2740).
    environment = root isa Scene ? _scene_render_environment(root) : nothing
    environment_intensity = root isa Scene ? _scene_environment_intensity(root) : 1.0
    irradiance = environment === nothing ? nothing : _LazySceneIrradiance(root, nothing)
    function visit(obj::AbstractObject3D, parent_world::Mat4, managed_visibility::Bool=false,
                   ancestor_forced::Bool=false)
        obj_visible = managed_visibility || is_visible(obj)
        forced = ancestor_forced || obj.id in force_ids
        # Match the lights writer: forced (animated) nodes propagate export to
        # their subtree so runtime visibility tracks can reveal them.
        (obj_visible || forced || obj.id in forced_subtree_ids) || return
        obj isa InstancedMesh &&
            _validate_instanced_mesh(obj, "WebGL export")
        world = parent_world * compute_local_matrix(obj)
        if obj isa LOD
            _validate_lod_levels(obj, "WebGL export LOD")
            push!(ancestor_ids, obj.id)
            push!(ancestor_visibility, obj_visible)
            level_ids = Set{Int}()
            for level in obj.levels
                child = level.object
                child.id in level_ids && continue
                push!(level_ids, child.id)
                obj.auto_update && push!(lod_path, (obj.id, child.id))
                visit(child, world, obj.auto_update, forced)
                obj.auto_update && pop!(lod_path)
            end
            for child in get_children(obj)
                child.id in level_ids || visit(child, world, false, forced)
            end
            pop!(ancestor_ids)
            pop!(ancestor_visibility)
            return
        end
        emit_drawable(drawable, drawable_world; kwargs...) =
            emit(_web_environment_drawable(drawable, environment, environment_intensity,
                                           irradiance),
                 drawable_world; kwargs..., parent_world=parent_world)
        if obj isa Mesh || obj isa SkinnedMesh
            if material_wireframe(obj.material)
                emit_drawable(obj, world; mode="lines", wireframe=true,
                              morph_target_ids=ancestor_ids,
                              visibility_target_ids=ancestor_ids,
                              visibility_values=ancestor_visibility,
                              visibility_extra_id=obj.id,
                              visibility_extra_value=obj_visible,
                              lod_path=lod_path)
            else
                emit_drawable(obj, world; mode="triangles",
                              morph_target_ids=ancestor_ids,
                              visibility_target_ids=ancestor_ids,
                              visibility_values=ancestor_visibility,
                              visibility_extra_id=obj.id,
                              visibility_extra_value=obj_visible,
                              lod_path=lod_path)
            end
        elseif obj isa InstancedMesh
            parent = world
            draw_mode = String(obj.draw_mode)
            wire_triangles = obj.draw_mode === :triangles && material_wireframe(obj.material)
            if !_web_material_transparent(obj.material)
                if wire_triangles
                    emit_drawable(obj, parent; mode="lines", wireframe=true,
                                  instance_matrices=obj.instance_matrices,
                                  instance_colors=obj.instance_colors,
                                  morph_target_ids=ancestor_ids,
                                  visibility_target_ids=ancestor_ids,
                                  visibility_values=ancestor_visibility,
                                  visibility_extra_id=obj.id,
                                  visibility_extra_value=obj_visible,
                                  lod_path=lod_path)
                else
                    emit_drawable(obj, parent; mode=draw_mode,
                                  instance_matrices=obj.instance_matrices,
                                  instance_colors=obj.instance_colors,
                                  morph_target_ids=ancestor_ids,
                                  visibility_target_ids=ancestor_ids,
                                  visibility_values=ancestor_visibility,
                                  visibility_extra_id=obj.id,
                                  visibility_extra_value=obj_visible,
                                  lod_path=lod_path)
                end
            else
                # Transparent instanced meshes are split into one draw per
                # instance for correct back-to-front sorting (each split bakes its
                # instance matrix into o.matrix). A single-instance draw is NOT
                # GPU-instanced, so the per-instance color attribute is inactive;
                # fold material_color × instance_color into the emitted base color
                # so transparent instances keep their colors like the opaque path.
                for (i, im) in enumerate(obj.instance_matrices)
                    ic = i <= length(obj.instance_colors) ? obj.instance_colors[i] : nothing
                    if wire_triangles
                        ov = ic === nothing ? nothing :
                             _web_color_mul(_web_material_color(obj.material), ic)
                        emit_drawable(obj, parent * im; mode="lines", wireframe=true,
                                      color_override=ov,
                                      instance_matrix=im,
                                      morph_target_ids=ancestor_ids,
                                      visibility_target_ids=ancestor_ids,
                                      visibility_values=ancestor_visibility,
                                      visibility_extra_id=obj.id,
                                      visibility_extra_value=obj_visible,
                                      lod_path=lod_path)
                    else
                        # shadow.glsl.js reads no vertex or instance colour.
                        ov = (ic === nothing || obj.material isa ShadowMaterial) ? nothing :
                             _web_color_mul(_web_material_color(obj.material), ic)
                        emit_drawable(obj, parent * im; mode=draw_mode,
                                      color_override=ov,
                                      instance_matrix=im,
                                      morph_target_ids=ancestor_ids,
                                      visibility_target_ids=ancestor_ids,
                                      visibility_values=ancestor_visibility,
                                      visibility_extra_id=obj.id,
                                      visibility_extra_value=obj_visible,
                                      lod_path=lod_path)
                    end
                end
            end
        elseif obj isa PointsObject
            emit_drawable(obj, world; mode="points",
                          morph_target_ids=ancestor_ids,
                          visibility_target_ids=ancestor_ids,
                          visibility_values=ancestor_visibility,
                          visibility_extra_id=obj.id,
                          visibility_extra_value=obj_visible,
                          lod_path=lod_path)
        elseif obj isa LineObject
            emit_drawable(obj, world; mode="line_strip",
                          morph_target_ids=ancestor_ids,
                          visibility_target_ids=ancestor_ids,
                          visibility_values=ancestor_visibility,
                          visibility_extra_id=obj.id,
                          visibility_extra_value=obj_visible,
                          lod_path=lod_path)
        elseif obj isa LineLoop
            emit_drawable(obj, world; mode="line_loop",
                          morph_target_ids=ancestor_ids,
                          visibility_target_ids=ancestor_ids,
                          visibility_values=ancestor_visibility,
                          visibility_extra_id=obj.id,
                          visibility_extra_value=obj_visible,
                          lod_path=lod_path)
        elseif obj isa LineSegments
            emit_drawable(obj, world; mode="lines",
                          morph_target_ids=ancestor_ids,
                          visibility_target_ids=ancestor_ids,
                          visibility_values=ancestor_visibility,
                          visibility_extra_id=obj.id,
                          visibility_extra_value=obj_visible,
                          lod_path=lod_path)
        elseif obj isa Sprite
            _validate_sprite_center(obj, "WebGL export Sprite")
            mat = obj.material
            geo = BufferGeometry(Float64[0.0, 0.0, 0.0,
                                         1.0, 0.0, 0.0,
                                         1.0, 1.0, 0.0,
                                         0.0, 1.0, 0.0],
                                 Float64[0.0, 0.0, 1.0,
                                         0.0, 0.0, 1.0,
                                         0.0, 0.0, 1.0,
                                         0.0, 0.0, 1.0],
                                 Float64[0.0, 0.0,
                                         1.0, 0.0,
                                         1.0, 1.0,
                                         0.0, 1.0],
                                 Int[1, 2, 3, 1, 3, 4], 4, 2)
            proxy = Mesh(geo, MeshBasicMaterial(color=_web_material_color(mat),
                                                opacity=_web_material_opacity(mat),
                                                transparent=_web_material_transparent(mat) ||
                                                            _web_material_texture(mat) isa Texture ||
                                                            _web_material_alpha_texture(mat) isa Texture,
                                                side=:double,
                                                blending=material_blending(mat),
                                                map=_web_material_texture(mat),
                                                alpha_map=_web_material_alpha_texture(mat),
                                                alpha_test=_web_material_alpha_test(mat),
                                                depth_test=_web_material_depth_test(mat),
                                                depth_write=_web_material_depth_write(mat));
                         name=obj.name)
            emit_drawable(proxy, world; mode="sprite",
                          transform_obj=obj,
                          morph_target_ids=ancestor_ids,
                          visibility_target_ids=ancestor_ids,
                          visibility_values=ancestor_visibility,
                          visibility_extra_id=obj.id,
                          visibility_extra_value=obj_visible,
                          lod_path=lod_path,
                          sprite_center=obj.center,
                          sprite_rotation=_web_material_sprite_rotation(mat),
                          sprite_size_attenuation=_web_material_sprite_size_attenuation(mat))
        end
        push!(ancestor_ids, obj.id)
        push!(ancestor_visibility, obj_visible)
        for child in get_children(obj)
            visit(child, world, false, forced)
        end
        pop!(ancestor_ids)
        pop!(ancestor_visibility)
    end
    visit(root, _render_parent_world(root))
    return nothing
end

# The drawable as the viewer draws it under the scene environment: a render
# proxy whose Standard/Physical material carries the environment, or whose
# Lambert/Phong material carries its irradiance, as the CPU renderers'
# `_prepare_scene_environment!` builds.
function _web_environment_drawable(drawable, environment, intensity::Float64, irradiance)
    environment === nothing && return drawable
    hasproperty(drawable, :material) || return drawable
    material = getproperty(drawable, :material)
    material isa AbstractMaterial || return drawable
    replaced = _scene_environment_material(material, environment, intensity, irradiance)
    return replaced === material ? drawable : _with_object_material(drawable, replaced)
end

function _web_collect_drawables(root::AbstractObject3D,
                                force_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                camera_distance::Real=0.0;
                                texture_registry::Union{Nothing,_WebTextureRegistry}=nothing,
                                env_texture_registry::Union{Nothing,_WebCubeTextureRegistry}=nothing)
    out = String[]
    function emit(obj, world; wireframe::Bool=false, kwargs...)
        (wireframe || texture_registry === nothing) ||
            _web_register_material_textures!(texture_registry, obj.material)
        (wireframe || env_texture_registry === nothing) ||
            _web_register_material_env_textures!(env_texture_registry, obj.material)
        push!(out, _web_drawable_json(obj, world; wireframe=wireframe, kwargs...,
                                      texture_registry=texture_registry,
                                      env_texture_registry=env_texture_registry))
        return nothing
    end
    _web_visit_drawables(emit, root, force_ids, camera_distance)
    return out
end

function _web_write_drawables_json(io::IO, root::AbstractObject3D,
                                   force_ids::Set{Int}=_WEB_EMPTY_ID_SET,
                                   camera_distance::Real=0.0,
                                   num_buf::Vector{UInt8}=_web_num_buffer();
                                   texture_registry::Union{Nothing,_WebTextureRegistry}=nothing,
                                   env_texture_registry::Union{Nothing,_WebCubeTextureRegistry}=nothing)
    write(io, '[')
    first = true
    function emit(obj, world; wireframe::Bool=false, kwargs...)
        (wireframe || texture_registry === nothing) ||
            _web_register_material_textures!(texture_registry, obj.material)
        (wireframe || env_texture_registry === nothing) ||
            _web_register_material_env_textures!(env_texture_registry, obj.material)
        first ? (first = false) : write(io, ',')
        _web_write_drawable_json(io, obj, world, num_buf; wireframe=wireframe, kwargs...,
                                 texture_registry=texture_registry,
                                 env_texture_registry=env_texture_registry)
        return nothing
    end
    _web_visit_drawables(emit, root, force_ids, camera_distance)
    write(io, ']')
    return nothing
end

# An alphaTest track that raises the alpha test of an alpha_to_coverage
# material above 0 would reach the viewer's hard test, where three.js takes a
# smoothstep over fwidth (the renderers raise on such a frame).
function _web_check_alpha_to_coverage_tracks(clip::AnimationClip)
    for tr in clip.tracks
        tr isa NumberKeyframeTrack && tr.property === :alpha_test || continue
        any(>(0.0), tr.values) || continue
        hasproperty(tr.target, :material) || continue
        mat = getproperty(tr.target, :material)
        (mat isa AbstractMaterial ? _material_alpha_to_coverage(mat) :
         mat isa AbstractVector && any(_material_alpha_to_coverage, mat)) &&
            throw(ArgumentError("the WebGL export cannot animate alpha_test above 0 on an alpha_to_coverage material (clip $(repr(clip.name))): three.js takes a smoothstep over fwidth there (alphatest_fragment.glsl.js)"))
    end
    return nothing
end

function _web_track_property_name(prop::Symbol)
    prop === :alpha_test && return "alphaTest"
    prop === :depth_test && return "depthTest"
    prop === :depth_write && return "depthWrite"
    prop === :normal_scale && return "normalScale"
    prop === :ground_color && return "groundColor"
    (prop === :line_width || prop === :lineWidth) && return "linewidth"
    (prop === :dash_size || prop === :dashSize) && return "dashSize"
    (prop === :gap_size || prop === :gapSize) && return "gapSize"
    (prop === :dash_scale || prop === :dashScale) && return "dashScale"
    prop === :gradient_steps && return "toonSteps"
    prop === :near && return "depthNear"
    prop === :far && return "depthFar"
    prop === :near_distance && return "depthNear"
    prop === :far_distance && return "depthFar"
    prop === :reference_position && return "distanceRef"
    prop === :specular && return "specularColor"
    prop === :emissive_intensity && return "emissiveIntensity"
    prop === :ao_map_intensity && return "aoIntensity"
    prop === :light_map_intensity && return "lightMapIntensity"
    prop === :env_map_intensity && return "envMapIntensity"
    prop === :clearcoat_roughness && return "clearcoatRoughness"
    prop === :clearcoat_normal_scale && return "clearcoatNormalScale"
    prop === :sheen_color && return "sheenColor"
    prop === :sheen_roughness && return "sheenRoughness"
    prop === :iridescence_ior && return "iridescenceIor"
    prop === :iridescence_thickness && return "iridescenceThickness"
    prop === :iridescence_thickness_min && return "iridescenceThicknessMinimum"
    prop === :specular_intensity && return "specularIntensity"
    prop === :specular_color && return "specularColor"
    prop === :attenuation_distance && return "attenuationDistance"
    prop === :attenuation_color && return "attenuationColor"
    prop === :anisotropy_rotation && return "anisotropyRotation"
    prop === :material_rotation && return "spriteRotation"
    prop === :size_attenuation && return "spriteSizeAttenuation"
    prop === :size && return "pointSize"
    return String(prop)
end

_web_track_property_name(prop::AbstractString) = String(prop)

function _web_track_property_name(tr::AbstractKeyframeTrack)
    if tr isa Union{QuaternionKeyframeTrack,CubicSplineQuaternionKeyframeTrack} && tr.property === :rotation
        return "quaternion"
    end
    tr.target isa AbstractCamera && tr.property in (:near, :far) && return String(tr.property)
    if tr.property === :size_attenuation
        tr.target isa PointsObject && return "pointSizeAttenuation"
        tr.target isa Sprite && return "spriteSizeAttenuation"
    end
    return _web_track_property_name(tr.property)
end

function _web_track_json_sizehint(tr::AbstractKeyframeTrack, value_components::Integer...)
    n_nums = length(tr.times)
    for n in value_components
        n_int = Int(n)
        n_nums = n_nums > typemax(Int) - n_int ? typemax(Int) : n_nums + n_int
    end
    return _web_sizehint_add(256, _web_num_array_sizehint(n_nums))
end

function _js_write_vec3_components_array(io::IO, values::AbstractVector{<:Vec3},
                                         num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    for v in values
        first ? (first = false) : write(io, ',')
        _js_write_num(io, v.x, num_buf)
        write(io, ',')
        _js_write_num(io, v.y, num_buf)
        write(io, ',')
        _js_write_num(io, v.z, num_buf)
    end
    write(io, ']')
    return nothing
end
function _js_write_vec3_components_array(io::IO, values::AbstractVector{<:Vec3})
    return _js_write_vec3_components_array(io, values, _web_num_buffer())
end

function _js_write_quat_components_array(io::IO, values::AbstractVector{<:Quaternion},
                                         num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    for q in values
        first ? (first = false) : write(io, ',')
        _js_write_num(io, q.x, num_buf)
        write(io, ',')
        _js_write_num(io, q.y, num_buf)
        write(io, ',')
        _js_write_num(io, q.z, num_buf)
        write(io, ',')
        _js_write_num(io, q.w, num_buf)
    end
    write(io, ']')
    return nothing
end
function _js_write_quat_components_array(io::IO, values::AbstractVector{<:Quaternion})
    return _js_write_quat_components_array(io, values, _web_num_buffer())
end

function _js_write_morph_weight_components_array(io::IO,
                                                 values::AbstractVector{<:AbstractVector},
                                                 stride::Integer,
                                                 mismatch_message::AbstractString,
                                                 num_buf::Vector{UInt8})
    write(io, '[')
    first = true
    for v in values
        length(v) == stride || error(mismatch_message)
        for x in v
            first ? (first = false) : write(io, ',')
            _js_write_num(io, x, num_buf)
        end
    end
    write(io, ']')
    return nothing
end
function _js_write_morph_weight_components_array(io::IO,
                                                 values::AbstractVector{<:AbstractVector},
                                                 stride::Integer,
                                                 mismatch_message::AbstractString)
    return _js_write_morph_weight_components_array(io, values, stride,
                                                   mismatch_message, _web_num_buffer())
end

_web_track_json_sizehint(tr::KeyframeTrack) =
    _web_track_json_sizehint(tr, _web_sizehint_mul(3, length(tr.values)),
                             length(tr.in_tangents), length(tr.out_tangents))
_web_track_json_sizehint(tr::NumberKeyframeTrack) =
    _web_track_json_sizehint(tr, length(tr.values), length(tr.in_tangents),
                             length(tr.out_tangents))
_web_track_json_sizehint(tr::BooleanKeyframeTrack) =
    (_web_check_bool_track(tr); _web_track_json_sizehint(tr, length(tr.values)))
_web_track_json_sizehint(tr::QuaternionKeyframeTrack) =
    _web_track_json_sizehint(tr, _web_sizehint_mul(4, length(tr.values)))

function _web_track_json_sizehint(tr::MorphWeightsKeyframeTrack)
    stride = isempty(tr.values) ? 0 : length(tr.values[1])
    return _web_track_json_sizehint(tr, _web_sizehint_mul(stride, length(tr.values)),
                                    length(tr.in_tangents), length(tr.out_tangents))
end

# The Bezier control points of a :bezier track (three.js settings.inTangents /
# outTangents layout), which the viewer's bezierSample reads; other tracks
# write nothing, so their JSON is unchanged.
function _web_write_bezier_tangents_json(io::IO, tr, num_buf::Vector{UInt8})
    tr.interpolation === :bezier || return nothing
    write(io, ",\"inTangents\":")
    _js_write_array(io, tr.in_tangents, num_buf)
    write(io, ",\"outTangents\":")
    _js_write_array(io, tr.out_tangents, num_buf)
    return nothing
end

function _web_track_json_sizehint(tr::CubicSplineMorphWeightsKeyframeTrack)
    stride = isempty(tr.values) ? 0 : length(tr.values[1])
    return _web_track_json_sizehint(tr,
                                    _web_sizehint_mul(stride, length(tr.values)),
                                    _web_sizehint_mul(stride, length(tr.in_tangents)),
                                    _web_sizehint_mul(stride, length(tr.out_tangents)))
end

_web_track_json_sizehint(tr::CubicSplineKeyframeTrack) =
    _web_track_json_sizehint(tr,
                             _web_sizehint_mul(3, length(tr.values)),
                             _web_sizehint_mul(3, length(tr.in_tangents)),
                             _web_sizehint_mul(3, length(tr.out_tangents)))
_web_track_json_sizehint(tr::CubicSplineQuaternionKeyframeTrack) =
    _web_track_json_sizehint(tr,
                             _web_sizehint_mul(4, length(tr.values)),
                             _web_sizehint_mul(4, length(tr.in_tangents)),
                             _web_sizehint_mul(4, length(tr.out_tangents)))

function _web_write_track_json(io::IO, tr::KeyframeTrack, num_buf::Vector{UInt8})
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"kind\":\"vec3\",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_vec3_components_array(io, tr.values, num_buf)
    _web_write_bezier_tangents_json(io, tr, num_buf)
    write(io, ",\"interpolation\":")
    _js_write_str(io, String(tr.interpolation))
    write(io, '}')
    return nothing
end

# A named morph track resolves the name on each node it drives (see
# Diff3D._node_morph_name_index); export that per-object 1-based index.
function _web_write_morph_components_json(io::IO, target::AbstractObject3D, name::String)
    write(io, ",\"morphComponents\":{")
    first = true
    visit(node) = begin
        if hasproperty(node, :morph_target_influences)
            k = _node_morph_name_index(node, name)
            if k != 0
                first ? (first = false) : write(io, ',')
                write(io, '"')
                _web_print_int(io, node.id)
                write(io, "\":")
                _web_print_int(io, k)
            end
        end
        foreach(visit, get_children(node))
    end
    visit(target)
    write(io, '}')
    return nothing
end

function _web_write_track_json(io::IO, tr::NumberKeyframeTrack, num_buf::Vector{UInt8})
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"component\":")
    _web_print_int(io, tr.component)
    isempty(tr.morph_name) || _web_write_morph_components_json(io, tr.target, tr.morph_name)
    write(io, ",\"kind\":\"number\",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_array(io, tr.values, num_buf)
    _web_write_bezier_tangents_json(io, tr, num_buf)
    write(io, ",\"interpolation\":")
    _js_write_str(io, String(tr.interpolation))
    write(io, '}')
    return nothing
end

# The Bool properties the player applies a track to: `visible` (applyAnimations),
# the boolean renderable fields setRenderableAnim writes (`transparent`,
# `depthTest`, `depthWrite` and the point and sprite size attenuation) and a
# texture's `matrix_auto_update` (setTextureAnim, for the slots of the
# player's textureAnimBindings). The player skips any other property, so a
# BooleanKeyframeTrack on one (`cast_shadow`, `wireframe`, `vertex_colors`,
# ...) is rejected instead of being silently dropped from the page.
const _WEB_BOOL_TRACK_PROPERTIES = ("visible", "transparent", "depthTest", "depthWrite",
                                    "pointSizeAttenuation", "spriteSizeAttenuation")
const _WEB_TEXTURE_TRACK_PREFIXES = (
    "clearcoat_normal_map_", "clearcoat_roughness_map_", "iridescence_thickness_map_",
    "specular_intensity_map_", "specular_color_map_", "specular_map_", "glossiness_map_",
    "sheen_roughness_map_", "sheen_color_map_", "transmission_map_", "thickness_map_",
    "iridescence_map_", "anisotropy_map_", "emissive_map_", "roughness_map_", "metalness_map_",
    "gradient_map_", "normal_map_", "alpha_map_", "light_map_", "ao_map_", "clearcoat_map_",
    "matcap_", "map_")

function _web_check_bool_track(tr::BooleanKeyframeTrack)
    name = _web_track_property_name(tr)
    name in _WEB_BOOL_TRACK_PROPERTIES && return name
    suffix = "matrix_auto_update"
    if endswith(name, suffix) &&
       chop(name; tail=ncodeunits(suffix)) in _WEB_TEXTURE_TRACK_PREFIXES
        return name
    end
    throw(ArgumentError("save_webgl_html: the web player cannot play a BooleanKeyframeTrack " *
                        "on :$(tr.property); it animates visible, transparent, depth_test, " *
                        "depth_write, size_attenuation and texture matrix_auto_update"))
end

# A Bool track plays as the step number track of its 0/1 values, which the
# player applies to the properties above with the mixers' `>= 0.5` reading.
function _web_write_track_json(io::IO, tr::BooleanKeyframeTrack, num_buf::Vector{UInt8})
    name = _web_check_bool_track(tr)
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, name)
    write(io, ",\"component\":0,\"kind\":\"number\",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":[")
    for (i, v) in enumerate(tr.values)
        i > 1 && write(io, ',')
        write(io, v ? '1' : '0')
    end
    write(io, "],\"interpolation\":\"step\"}")
    return nothing
end

# No string property changes what the player draws, so a string track cannot
# be played there.
@noinline _web_throw_string_track() = throw(ArgumentError(
    "save_webgl_html: the web player cannot play a StringKeyframeTrack (no string property is drawn)"))
_web_track_json_sizehint(::StringKeyframeTrack) = _web_throw_string_track()
_web_write_track_json(::IO, ::StringKeyframeTrack, ::Vector{UInt8}) = _web_throw_string_track()

function _web_write_track_json(io::IO, tr::QuaternionKeyframeTrack, num_buf::Vector{UInt8})
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"kind\":\"quat\",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_quat_components_array(io, tr.values, num_buf)
    write(io, ",\"interpolation\":")
    _js_write_str(io, String(tr.interpolation))
    write(io, '}')
    return nothing
end

function _web_write_track_json(io::IO, tr::MorphWeightsKeyframeTrack, num_buf::Vector{UInt8})
    stride = isempty(tr.values) ? 0 : length(tr.values[1])
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"kind\":\"weights\",\"stride\":")
    _web_print_int(io, stride)
    write(io, ",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_morph_weight_components_array(io, tr.values, stride,
                                            "morph-weight keyframes must have matching lengths",
                                            num_buf)
    _web_write_bezier_tangents_json(io, tr, num_buf)
    write(io, ",\"interpolation\":")
    _js_write_str(io, String(tr.interpolation))
    write(io, '}')
    return nothing
end

function _web_write_track_json(io::IO, tr::CubicSplineMorphWeightsKeyframeTrack,
                               num_buf::Vector{UInt8})
    stride = isempty(tr.values) ? 0 : length(tr.values[1])
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"kind\":\"weights\",\"stride\":")
    _web_print_int(io, stride)
    write(io, ",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_morph_weight_components_array(io, tr.values, stride,
                                            "morph-weight keyframes must have matching lengths",
                                            num_buf)
    write(io, ",\"inTangents\":")
    _js_write_morph_weight_components_array(io, tr.in_tangents, stride,
                                            "morph-weight in-tangents must match keyframe length",
                                            num_buf)
    write(io, ",\"outTangents\":")
    _js_write_morph_weight_components_array(io, tr.out_tangents, stride,
                                            "morph-weight out-tangents must match keyframe length",
                                            num_buf)
    write(io, ",\"interpolation\":\"cubicspline\"}")
    return nothing
end

function _web_write_track_json(io::IO, tr::CubicSplineKeyframeTrack,
                               num_buf::Vector{UInt8})
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"kind\":\"vec3\",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_vec3_components_array(io, tr.values, num_buf)
    write(io, ",\"inTangents\":")
    _js_write_vec3_components_array(io, tr.in_tangents, num_buf)
    write(io, ",\"outTangents\":")
    _js_write_vec3_components_array(io, tr.out_tangents, num_buf)
    write(io, ",\"interpolation\":\"cubicspline\"}")
    return nothing
end

function _web_write_track_json(io::IO, tr::CubicSplineQuaternionKeyframeTrack,
                               num_buf::Vector{UInt8})
    write(io, "{\"target\":")
    _web_print_int(io, tr.target.id)
    write(io, ",\"property\":")
    _js_write_str(io, _web_track_property_name(tr))
    write(io, ",\"kind\":\"quat\",\"times\":")
    _js_write_array(io, tr.times, num_buf)
    write(io, ",\"values\":")
    _js_write_quat_components_array(io, tr.values, num_buf)
    write(io, ",\"inTangents\":")
    _js_write_quat_components_array(io, tr.in_tangents, num_buf)
    write(io, ",\"outTangents\":")
    _js_write_quat_components_array(io, tr.out_tangents, num_buf)
    write(io, ",\"interpolation\":\"cubicspline\"}")
    return nothing
end

function _web_write_track_json(io::IO, tr::AbstractKeyframeTrack)
    return _web_write_track_json(io, tr, _web_num_buffer())
end

function _web_clip_json_sizehint(clip::AnimationClip)
    sizehint = 256
    for track in clip.tracks
        sizehint = _web_sizehint_add(sizehint, _web_track_json_sizehint(track))
    end
    return sizehint
end

function _web_write_clip_json(io::IO, clip::AnimationClip, num_buf::Vector{UInt8})
    write(io, "{\"name\":")
    _js_write_str(io, clip.name)
    write(io, ",\"duration\":")
    _js_write_num(io, clip.duration, num_buf)
    write(io, ",\"loop\":")
    _js_write_str(io, String(clip.loop))
    write(io, ",\"repetitions\":")
    _web_print_int(io, clip.repetitions)
    write(io, ",\"clampWhenFinished\":")
    write(io, clip.clamp_when_finished ? "true" : "false")
    write(io, ",\"timeScale\":")
    _js_write_num(io, clip.time_scale, num_buf)
    clip.blend_mode === :additive && write(io, ",\"blendMode\":\"additive\"")
    write(io, ",\"tracks\":[")
    for (i, track) in enumerate(clip.tracks)
        i == 1 || write(io, ',')
        _web_write_track_json(io, track, num_buf)
    end
    write(io, "]}")
    return nothing
end

function _web_write_clip_json(io::IO, clip::AnimationClip)
    return _web_write_clip_json(io, clip, _web_num_buffer())
end

function _web_clip_json(clip::AnimationClip)
    io = IOBuffer(sizehint=_web_clip_json_sizehint(clip))
    _web_write_clip_json(io, clip)
    return String(take!(io))
end

function _web_position_float_count(obj, geo::BufferGeometry)
    obj isa SkinnedMesh && return length(geo.positions)
    if hasproperty(obj, :morph_target_influences)
        influences = getproperty(obj, :morph_target_influences)
        _has_active_morph_influences(influences) && return 3 * geo.n_vertices
    end
    return length(geo.positions)
end

function _web_registry_json_sizehint(texture_registry::_WebTextureRegistry,
                                     env_texture_registry::_WebCubeTextureRegistry)
    sizehint = 64
    for tex in texture_registry.textures
        H, W, _ = size(tex.data)
        sizehint = _web_sizehint_add(sizehint, _web_texture_json_sizehint(H, W) + 32)
    end
    for env in env_texture_registry.textures
        sizehint = _web_sizehint_add(sizehint, _web_env_json_sizehint(env) + 32)
    end
    return sizehint
end

function _web_case_json_stream_sizehint(case::WebGLExportCase)
    animation_target_ids = _web_case_animation_target_ids(case.animations)
    texture_registry = _web_texture_registry()
    env_texture_registry = _web_cube_texture_registry()
    sizehint = _web_sizehint_add(8192, _web_camera_json_sizehint(case.camera))
    sizehint = _web_sizehint_add(sizehint, _web_sizehint_mul(4096, length(case.animations) + 1))
    _web_for_each_transform_node(case.scene, animation_target_ids, case.camera) do obj, world, parent_world, num_buf, context
        sizehint = _web_sizehint_add(sizehint, _web_transform_node_json_sizehint(obj) + 1)
    end
    function emit(obj, world; wireframe::Bool=false, kwargs...)
        wireframe || _web_register_material_textures!(texture_registry, obj.material)
        wireframe || _web_register_material_env_textures!(env_texture_registry, obj.material)
        geo = obj.geometry
        sizehint = _web_sizehint_add(
            sizehint,
            _web_drawable_json_sizehint(obj, geo, _web_position_float_count(obj, geo)) + 1,
        )
        return nothing
    end
    _web_visit_drawables(emit, case.scene, animation_target_ids, case.radius)
    sizehint = _web_sizehint_add(sizehint,
                                 _web_registry_json_sizehint(texture_registry,
                                                             env_texture_registry))
    for clip in case.animations
        sizehint = _web_sizehint_add(sizehint, _web_clip_json_sizehint(clip))
    end
    return min(_WEB_JSON_ARRAY_SIZEHINT_LIMIT, sizehint)
end

struct _WebDrawableStream{T<:AbstractObject3D,S<:Set{Int},R<:Real,G,H}
    root::T
    force_ids::S
    camera_distance::R
    texture_registry::G
    env_texture_registry::H
end

struct _WebTransformNodeStream{T<:AbstractObject3D,S<:Set{Int}}
    root::T
    force_ids::S
    camera::Union{Nothing,AbstractCamera,ArrayCamera}
end

_WebTransformNodeStream(root, force_ids) = _WebTransformNodeStream(root, force_ids, nothing)

function _web_write_transform_nodes_json(io::IO, nodes::AbstractVector{<:AbstractString},
                                         num_buf::Vector{UInt8})
    write(io, '[')
    for (i, node) in enumerate(nodes)
        i == 1 || write(io, ',')
        write(io, node)
    end
    write(io, ']')
    return nothing
end

function _web_write_transform_nodes_json(io::IO, nodes::_WebTransformNodeStream,
                                         num_buf::Vector{UInt8})
    write(io, '[')
    first_node = Ref(true)
    _web_for_each_transform_node(nodes.root, nodes.force_ids, nodes.camera) do obj, world, parent_world, node_num_buf, context
        if first_node[]
            first_node[] = false
        else
            write(io, ',')
        end
        _web_write_transform_node_json(io, obj, world, parent_world, node_num_buf; context...)
    end
    write(io, ']')
    return nothing
end

function _web_write_objects_json(io::IO, objects::AbstractVector{<:AbstractString},
                                 num_buf::Vector{UInt8})
    write(io, '[')
    for (i, obj) in enumerate(objects)
        i == 1 || write(io, ',')
        write(io, obj)
    end
    write(io, ']')
    return nothing
end

function _web_write_objects_json(io::IO, objects::_WebDrawableStream,
                                 num_buf::Vector{UInt8})
    return _web_write_drawables_json(io, objects.root, objects.force_ids,
                                     objects.camera_distance, num_buf;
                                     texture_registry=objects.texture_registry,
                                     env_texture_registry=objects.env_texture_registry)
end

struct _WebLightsStream
    scene::Scene
    force_ids::Set{Int}
    stale_shadow_ids::Set{Int}
    dynamic_shadow_ids::Set{Int}
    dynamic_spot_shadow_ids::Set{Int}
    dynamic_point_shadow_ids::Set{Int}
end

function _web_case_light_stream(case::WebGLExportCase,
                                animation_target_ids::Set{Int})
    no_animations = isempty(case.animations)
    return _WebLightsStream(
        case.scene,
        animation_target_ids,
        no_animations ? _WEB_EMPTY_ID_SET :
            _web_stale_shadow_light_ids(case.scene, case.animations),
        no_animations ? _WEB_EMPTY_ID_SET :
            _web_dynamic_directional_shadow_light_ids(case.scene, case.animations),
        no_animations ? _WEB_EMPTY_ID_SET :
            _web_dynamic_spot_shadow_light_ids(case.scene, case.animations),
        no_animations ? _WEB_EMPTY_ID_SET :
            _web_dynamic_point_shadow_light_ids(case.scene, case.animations))
end

function _web_write_lights_part(io::IO, lights_json::AbstractString,
                                num_buf::Vector{UInt8})
    write(io, lights_json)
    return nothing
end

function _web_write_lights_part(io::IO, lights::_WebLightsStream,
                                num_buf::Vector{UInt8})
    _web_write_lights_json(io, lights.scene, lights.force_ids, lights.stale_shadow_ids,
                           lights.dynamic_shadow_ids, lights.dynamic_spot_shadow_ids,
                           lights.dynamic_point_shadow_ids;
                           num_buf=num_buf)
    return nothing
end

function _web_write_case_json_parts(io::IO, case::WebGLExportCase,
                                    lights_json,
                                    nodes,
                                    objects,
                                    texture_registry::_WebTextureRegistry,
                                    env_texture_registry::_WebCubeTextureRegistry,
                                    num_buf::Vector{UInt8})
    write(io, "{\"id\":")
    _js_write_str(io, case.id)
    write(io, ",\"title\":")
    _js_write_str(io, case.title)
    write(io, ",\"subtitle\":")
    _js_write_str(io, case.subtitle)
    write(io, ",\"background\":")
    _js_write_color(io, _scene_clear_color(case.scene), num_buf)
    _web_write_background_texture_json(io, case.scene, num_buf)
    write(io, ",\"fog\":")
    write(io, _web_fog_json(case.scene.fog))
    write(io, ",\"target\":")
    _js_write_vec(io, case.target, num_buf)
    write(io, ",\"radius\":")
    _js_write_num(io, case.radius, num_buf)
    write(io, ",\"height\":")
    _js_write_num(io, case.height, num_buf)
    write(io, ",\"fov\":")
    _js_write_num(io, case.fov, num_buf)
    write(io, ",\"camera\":")
    _web_write_camera_json_validated(io, case.camera, num_buf)
    write(io, ",\"toneMapping\":")
    _js_write_str(io, String(case.tone_mapping))
    write(io, ",\"toneMappingMode\":")
    _web_print_int(io, _web_tone_mapping_id(case.tone_mapping))
    write(io, ",\"toneExposure\":")
    _js_write_num(io, case.tone_exposure, num_buf)
    write(io, ",\"outputColorSpace\":")
    _js_write_str(io, String(case.output_color_space))
    write(io, ",\"outputColorSpaceMode\":")
    _web_print_int(io, _web_output_color_space_id(case.output_color_space))
    write(io, ",\"clippingPlanes\":[")
    for (i, plane) in enumerate(case.clipping_planes)
        i == 1 || write(io, ',')
        _js_write_plane(io, plane, num_buf)
    end
    write(io, "],\"lights\":")
    _web_write_lights_part(io, lights_json, num_buf)
    write(io, ",\"nodes\":")
    _web_write_transform_nodes_json(io, nodes, num_buf)
    write(io, ",\"objects\":")
    _web_write_objects_json(io, objects, num_buf)
    write(io, ",\"textures\":")
    _web_write_texture_registry_json(io, texture_registry, num_buf)
    write(io, ",\"envTextures\":")
    _web_write_env_texture_registry_json(io, env_texture_registry, num_buf)
    write(io, ",\"animations\":[")
    for (i, clip) in enumerate(case.animations)
        i == 1 || write(io, ',')
        _web_write_clip_json(io, clip, num_buf)
    end
    write(io, "]}")
    return nothing
end

function _web_case_json(case::WebGLExportCase)
    _validate_webgl_export_case(case)
    io = IOBuffer(sizehint=_web_case_json_stream_sizehint(case))
    _web_write_case_json_validated(io, case)
    return String(take!(io))
end

function _web_write_case_json_validated(io::IO, case::WebGLExportCase)
    animation_target_ids = _web_case_animation_target_ids(case.animations)
    lights_json = _web_case_light_stream(case, animation_target_ids)
    nodes = _WebTransformNodeStream(case.scene, animation_target_ids, case.camera)
    texture_registry = _web_texture_registry()
    env_texture_registry = _web_cube_texture_registry()
    objects = _WebDrawableStream(case.scene, animation_target_ids, case.radius,
                                 texture_registry, env_texture_registry)
    _web_write_case_json_parts(io, case, lights_json, nodes, objects,
                               texture_registry, env_texture_registry, _web_num_buffer())
    return nothing
end

function _web_write_case_json(io::IO, case::WebGLExportCase)
    _validate_webgl_export_case(case)
    return _web_write_case_json_validated(io, case)
end

function _web_light_caps(cases::AbstractVector{WebGLExportCase})
    max_dir = max_point = max_spot = max_hemi = max_rect = max_probe = 0
    for case in cases
        force_ids = _web_case_animation_target_ids(case.animations)
        dir = point = spot = hemi = rect = probe = 0
        traverse(case.scene, obj -> begin
            obj isa AbstractLight || return
            _web_visible_or_forced(obj, force_ids) || return
            if obj isa DirectionalLight
                dir += 1
            elseif obj isa PointLight
                point += 1
            elseif obj isa SpotLight
                spot += 1
            elseif obj isa HemisphereLight
                hemi += 1
            elseif obj isa RectAreaLight
                rect += 1
            elseif obj isa LightProbe && !_web_light_probe_order1_nonnegative(obj)
                # Each probe whose order-1 term can go negative takes its own clamp.
                probe += 1
            end
        end)
        max_dir = max(max_dir, dir)
        max_point = max(max_point, point)
        max_spot = max(max_spot, spot)
        max_hemi = max(max_hemi, hemi)
        max_rect = max(max_rect, rect)
        max_probe = max(max_probe, probe)
    end
    return (dir=max(1, max_dir), point=max(1, max_point), spot=max(1, max_spot),
            hemi=max(1, max_hemi), rect=max(1, max_rect), probe=max(1, max_probe))
end

# Serialization emits one small write per number and separator. IOStream locks
# on every write and IOBuffer checks capacity on every write, so the data JSON
# goes through this fixed-size staging buffer (bounded memory, one write to the
# destination per 64 KiB chunk).
const _WEB_STAGING_BYTES = 1 << 16

mutable struct _WebStagedIO{T<:IO} <: IO
    io::T
    buf::Vector{UInt8}
    n::Int
end

_WebStagedIO(io::IO) = _WebStagedIO(io, Vector{UInt8}(undef, _WEB_STAGING_BYTES), 0)

# Each task keeps one staging buffer and lends it to one export at a time, so
# repeated exports do not allocate 64 KiB each. A nested export on the same
# task (the buffer is already lent) gets a buffer of its own.
mutable struct _WebStagingSlot
    buf::Vector{UInt8}
    lent::Bool
end

const _WEB_STAGING_KEY = _WebStagingSlot

function _web_staging_slot()
    return get!(() -> _WebStagingSlot(Vector{UInt8}(undef, _WEB_STAGING_BYTES), false),
                task_local_storage(), _WEB_STAGING_KEY)::_WebStagingSlot
end

function _web_flush_staged!(s::_WebStagedIO)
    if s.n > 0
        GC.@preserve s unsafe_write(s.io, pointer(s.buf), UInt(s.n))
        s.n = 0
    end
    return nothing
end

@inline function Base.write(s::_WebStagedIO, b::UInt8)
    s.n == length(s.buf) && _web_flush_staged!(s)
    s.n += 1
    @inbounds s.buf[s.n] = b
    return 1
end

function Base.unsafe_write(s::_WebStagedIO, p::Ptr{UInt8}, nb::UInt)
    n = Int(nb)
    if n > length(s.buf) - s.n
        _web_flush_staged!(s)
        n >= length(s.buf) && return unsafe_write(s.io, p, nb)
    end
    GC.@preserve s unsafe_copyto!(pointer(s.buf, s.n + 1), p, n)
    s.n += n
    return n
end

function _web_write_data_json_validated(io::IO,
                                        cases::AbstractVector{WebGLExportCase})
    slot = _web_staging_slot()
    if slot.lent
        staged = _WebStagedIO(io)
        _web_write_data_json_cases(staged, cases)
        _web_flush_staged!(staged)
        return nothing
    end
    slot.lent = true
    try
        staged = _WebStagedIO(io, slot.buf, 0)
        _web_write_data_json_cases(staged, cases)
        _web_flush_staged!(staged)
    finally
        slot.lent = false
    end
    return nothing
end

function _web_write_data_json_cases(io::IO, cases::AbstractVector{WebGLExportCase})
    write(io, "{\"cases\":[")
    for (i, case) in enumerate(cases)
        i == 1 || write(io, ',')
        _web_write_case_json_validated(io, case)
    end
    write(io, "]}")
    return nothing
end

function _web_write_data_json(io::IO, cases::AbstractVector{WebGLExportCase})
    for case in cases
        _validate_webgl_export_case(case)
    end
    return _web_write_data_json_validated(io, cases)
end

# Writes `text` with each needle's occurrences replaced, earliest match first (the first
# needle in `rewrites` wins a tie). Each needle's next match is kept and searched again only
# once the write position has passed it, so the cost is one pass over `text` per needle
# rather than one per needle and replacement.
function _web_write_rewritten(io::IO, text::AbstractString, rewrites)
    i = firstindex(text)
    stop = lastindex(text)
    matches = Union{Nothing,UnitRange{Int}}[findnext(first(r), text, i) for r in rewrites]
    while i <= stop
        best = 0
        for k in eachindex(matches)
            range = matches[k]
            range === nothing && continue
            if first(range) < i
                range = matches[k] = findnext(first(rewrites[k]), text, i)
                range === nothing && continue
            end
            if best == 0 || first(range) < first(matches[best]::UnitRange{Int})
                best = k
            end
        end
        if best == 0
            write(io, SubString(text, i, stop))
            break
        end
        best_range = matches[best]::UnitRange{Int}
        if first(best_range) > i
            write(io, SubString(text, i, prevind(text, first(best_range))))
        end
        replacement = last(rewrites[best])
        if replacement isa Function
            replacement(io)
        else
            write(io, replacement)
        end
        i = nextind(text, last(best_range))
    end
    return nothing
end

# three.js DFGLUTData.js, which Julia's `_DFG_LUT` holds, for the viewer's DFG texture: each
# texel's x and y as 16-bit fixed point (high byte, low byte) in RGBA8, which WebGL 1 can
# upload without float-texture extensions. The table's half floats lie in [0, 1].
const _WEB_DFG_LUT_BYTES = let bytes = UInt8[]
    for v in _DFG_LUT
        q = round(Int, v * 65535)
        push!(bytes, UInt8(q >> 8), UInt8(q & 0xff))
    end
    bytes
end

# The bytes in base64 (RFC 4648, padded), for the page's atob: 1368 characters where a
# decimal list takes about 3.6 KB.
const _WEB_DFG_LUT_BASE64 = let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/",
                                bytes = _WEB_DFG_LUT_BYTES, out = IOBuffer()
    for i in 1:3:length(bytes)
        n = min(3, length(bytes) - i + 1)
        word = UInt32(bytes[i]) << 16
        n > 1 && (word |= UInt32(bytes[i + 1]) << 8)
        n > 2 && (word |= UInt32(bytes[i + 2]))
        for k in 0:3
            write(out, k <= n ? alphabet[Int((word >> (18 - 6k)) & 0x3f) + 1] : '=')
        end
    end
    String(take!(out))
end

function _web_write_webgl_html(io::IO, data_json::String, title::String;
                               light_caps=(dir=4, point=4, spot=4, hemi=4, rect=4),
                               extra_rewrites=(), chrome::Bool=true,
                               render_order::Bool=false,
                               material_features::Bool=false,
                               basic_specular_map::Bool=false,
                               env_map_rotation::Bool=false,
                               phong_specular_strength::Bool=false,
                               viewer_features=_WEB_NO_VIEWER_FEATURES,
                               material_state::Bool=false,
                               alpha_to_coverage::Bool=false)
    _web_validate_title(title)
    max_dir = max(1, Int(light_caps.dir))
    max_point = max(1, Int(light_caps.point))
    max_spot = max(1, Int(light_caps.spot))
    max_hemi = max(1, Int(light_caps.hemi))
    max_rect = max(1, Int(light_caps.rect))
    # Caps written before probes had one (2.0 callers) keep the other lights' default of 4.
    max_probe = max(1, Int(get(light_caps, :probe, 4)))
    probe_glsl = viewer_features.light_probes ? " const int MAX_PROBE=$max_probe;" : ""
    probe_js = viewer_features.light_probes ? " const MAX_PROBE=$max_probe;" : ""
    html = """
<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>$(_html_escape(title))</title>
  <style>
    :root { color-scheme: dark; --bg:#080b10; --panel:#111821; --text:#f2f7ff; --muted:#9eb0c4; --edge:#273443; --accent:#50c8ff; }
    * { box-sizing:border-box; }
    body { margin:0; background:var(--bg); color:var(--text); font-family:Inter, ui-sans-serif, system-ui, -apple-system, BlinkMacSystemFont, "Segoe UI", sans-serif; }
    main { width:min(1220px, calc(100vw - 28px)); margin:0 auto; padding:24px 0 34px; }
    header { display:flex; justify-content:space-between; align-items:end; gap:16px; margin-bottom:16px; }
    h1 { margin:0 0 6px; font-size:26px; letter-spacing:0; }
    p { margin:0; color:var(--muted); line-height:1.45; }
    .top { display:flex; flex-wrap:wrap; justify-content:flex-end; align-items:center; gap:10px; }
    .controls { display:flex; align-items:center; gap:9px; padding:8px 10px; border:1px solid var(--edge); border-radius:8px; background:var(--panel); }
    .controls button { width:34px; height:30px; display:grid; place-items:center; text-align:center; padding:0; border-radius:6px; }
    .controls label { display:flex; align-items:center; gap:8px; color:var(--muted); font-size:12px; white-space:nowrap; }
    .controls input { width:116px; accent-color:var(--accent); }
    .controls output { min-width:32px; color:var(--text); font-variant-numeric:tabular-nums; text-align:right; }
    .layout { display:grid; grid-template-columns:minmax(0, 1fr) 300px; gap:16px; align-items:start; }
    .stage { position:sticky; top:16px; border:1px solid var(--edge); border-radius:8px; overflow:hidden; background:#020305; }
    canvas { display:block; width:100%; aspect-ratio:16 / 10; touch-action:none; cursor:grab; }
    canvas:active { cursor:grabbing; }
    .bar { display:flex; justify-content:space-between; gap:12px; padding:12px 14px; background:var(--panel); border-top:1px solid var(--edge); }
    .bar strong { font-size:14px; }
    .bar span { color:var(--muted); font-size:13px; text-align:right; }
    .cases { display:grid; gap:10px; }
    button { text-align:left; border:1px solid var(--edge); border-radius:8px; background:var(--panel); color:var(--text); padding:12px; cursor:pointer; }
    button.active { border-color:var(--accent); background:#102233; box-shadow:0 0 0 1px rgba(80,200,255,.3) inset; }
    button strong { display:block; font-size:14px; margin-bottom:5px; }
    button span { display:block; color:var(--muted); font-size:12px; line-height:1.35; }
    @media (max-width: 840px) { header { display:block; } .layout { grid-template-columns:1fr; } .cases { grid-template-columns:repeat(auto-fit, minmax(220px,1fr)); } }
    $(chrome ? "" : "header,.top,.bar,#cases{display:none!important}.layout{display:block}main{width:100vw;max-width:none;margin:0;padding:0}.stage{position:static;border:0;border-radius:0}canvas{aspect-ratio:auto;height:100vh}")
  </style>
</head>
<body>
  <main>
    <header>
      <div>
        <h1>Diff3D.jl Live WebGL Showcase</h1>
        <p>Scenes, geometry, materials, instancing, and keyframes are exported from Diff3D.jl. Drag to orbit; wheel to zoom.</p>
      </div>
      <div class="top">
        <div class="controls" aria-label="Animation playback">
          <button id="playToggle" type="button" title="Pause animation" aria-label="Pause animation">||</button>
          <label for="speed">Speed <input id="speed" type="range" min="0" max="2.5" step="0.05" value="1"><output id="speedValue">1.00x</output></label>
        </div>
        <p id="stats">loading</p>
      </div>
    </header>
    <section class="layout">
      <div class="stage">
        <canvas id="canvas"></canvas>
        <div class="bar"><strong id="title"></strong><span id="subtitle"></span></div>
      </div>
      <nav id="cases" class="cases"></nav>
    </section>
  </main>
  <script>
  // One surface reports what the viewer could not do: a banner line per distinct problem, plus
  // console.error. render() rewrites #stats on every frame, so a report written only there was
  // erased within one frame. The banner is a fixed overlay on <body>, not a child of <header>:
  // chrome=false hides header/.top/.bar/#cases with display:none!important. Its lines are capped
  // so a page that fails in many ways still leaves the canvas usable.
  const DIAG_SEEN=new Set(), DIAG_MAX_LINES=8;
  let diagEl=null, diagLines=0;
  function diagBanner(){ if(diagEl&&diagEl.isConnected) return diagEl; diagEl=document.createElement("p"); diagEl.id="diag"; diagEl.setAttribute("role","alert"); diagEl.style.cssText="position:fixed;top:0;left:0;right:0;z-index:2147483647;display:block!important;margin:0;padding:.35rem .6rem;background:#7a1520;color:#fff;font:600 12px/1.45 ui-monospace,SFMono-Regular,monospace;white-space:pre-wrap"; document.body.appendChild(diagEl); return diagEl; }
  function diagReport(kind,msg){ if(DIAG_SEEN.has(kind)) return; DIAG_SEEN.add(kind); const line="Diff3D: "+msg; try{ console.error(line); }catch(_){} if(diagLines>=DIAG_MAX_LINES) return; try{ const el=diagBanner(); el.textContent=el.textContent?el.textContent+"\\n"+line:line; diagLines++; }catch(_){} }
  function reportStartupError(err){
    const el=document.getElementById("stats");
    const msg=err&&(err.message||err.description)?(err.message||err.description):String(err||"unknown error");
    if(el) el.textContent="error: "+msg;
    diagReport("error:"+msg,msg);
  }
  window.addEventListener("error",e=>reportStartupError(e.error||e.message));
  window.addEventListener("unhandledrejection",e=>reportStartupError(e.reason));
  const DATA = $data_json;
  const canvas = document.getElementById("canvas");
  canvas.tabIndex = 0;
  // Context loss is handled as three.js WebGLRenderer.js does: the listeners are registered before
  // getContext, because a creation failure is dispatched during that call (:402-405, #12753); the
  // loss is preventDefault()ed, without which the browser never restores the context (:1113-1121);
  // nothing draws while it is lost (:1646); and the restore rebuilds every GPU resource from the
  // scene's CPU data (:1123-1143, initGLResources below). The render loop pauses while the context
  // is lost and the restore re-arms it. A viewer whose start-up threw has no render loop to resume,
  // so, like three.js, which removes these listeners when its set-up throws (:431-436), it ignores
  // loss and restore and keeps its start-up report. Events are dispatched only after this script
  // has finished, so viewerStarted is false in a handler exactly when start-up threw.
  let contextLost=false, needsGLRebuild=false, viewerStarted=false, contextLostEvents=0, contextRestoreCount=0, glRebuildCount=0, contextLostFrames=0, contextCreationError=null, lastContextEvent=null;
  function reportContextState(msg){ const el=document.getElementById("stats"); if(el) el.textContent=msg; try{ console.warn("Diff3D: "+msg); }catch(_){} }
  canvas.addEventListener("webglcontextcreationerror",e=>{ contextCreationError=(e&&e.statusMessage)||"no reason reported"; },false);
  canvas.addEventListener("webglcontextlost",e=>{ if(!viewerStarted) return; e.preventDefault(); contextLost=true; contextLostEvents++; lastContextEvent="lost"; reportContextState("GPU context lost - waiting for the browser to restore it"); },false);
  canvas.addEventListener("webglcontextrestored",()=>{ if(!viewerStarted) return; contextLost=false; contextRestoreCount++; needsGLRebuild=true; lastContextEvent="restored"; reportContextState("GPU context restored - rebuilding GPU resources"); scheduleRender(); },false);
  const gl = canvas.getContext("webgl", {antialias:true, preserveDrawingBuffer:true});
  if (!gl) throw new Error("WebGL is not available"+(contextCreationError?": "+contextCreationError:""));
  // three.js reads gl.getError() only in its failed-link report (WebGLProgram.js:895); its other
  // failures surface through checked link status and its own warnings. Nothing else here reports a
  // GL error, so the viewer drains the queue itself, never per draw: at start-up, and after a
  // presented frame at most once per GL_ERROR_DRAIN_INTERVAL_MS, and then only when the pipeline
  // is demonstrably shallow. getError returns only after the GPU process has run every command
  // queued before it, so a drain after every frame holds the page's main thread for as long as
  // the GPU takes to catch up: Chromium on SwiftShader under heavy CPU load counted the first
  // frames of a two-view fixture after about 190 s with one, and after 0.2 s without. An error
  // flag stays set until it is read, so draining once a second still reports every error code
  // raised, at the first frame drawn after the second is up, for at most one GPU wait per second.
  // A fixed interval is still not enough on a software rasterizer: when the GPU falls behind,
  // the command queue holds every submitted frame until it is consumed, and a drain waits for
  // all of it (a heavy instanced scene queued minutes of raster work, so one getError held the
  // main thread for over four minutes). render() tells us when that is true: once the queue is
  // full its GL calls block until slots free, so a slow render proves a drain would stall for
  // the whole backlog. A drain therefore runs only after a frame that returned quickly — a
  // queue that accepts commands without backpressure is shallow — and an expensive drain
  // stretches the next interval by GL_ERROR_DRAIN_BACKOFF times its own cost, so cheap
  // pipelines keep the one-second cadence while saturated ones drain rarely instead of
  // starving the page.
  // The drain bound is only a guard: each error flag is returned once and then NO_ERROR.
  // CONTEXT_LOST_WEBGL belongs to the context-loss handlers, not to this report.
  const GL_ERROR_NAMES={1280:"INVALID_ENUM",1281:"INVALID_VALUE",1282:"INVALID_OPERATION",1285:"OUT_OF_MEMORY",1286:"INVALID_FRAMEBUFFER_OPERATION"}, GL_ERROR_DRAIN_LIMIT=16, GL_ERROR_DRAIN_INTERVAL_MS=1000, GL_ERROR_DRAIN_FRAME_BUDGET_MS=250, GL_ERROR_DRAIN_BACKOFF=20, GL_ERROR_DRAIN_START_DELAY_MS=4000;
  // glErrorFrames counts the drains that found an error, glErrorDrainsSkipped the due drains a
  // slow frame put off; the first frame drain waits out the
  // start delay so a heavy scene is already in the backpressured regime and skips instead.
  let glErrorFrames=0, glErrorTotal=0, lastGlError=0, nextGlErrorDrainMs=0, glErrorDrainsSkipped=0;
  function checkGlErrors(where){ let first=0; for(let i=0;i<GL_ERROR_DRAIN_LIMIT;i++){ const e=gl.getError(); if(e===gl.NO_ERROR) break; if(e===gl.CONTEXT_LOST_WEBGL) continue; glErrorTotal++; lastGlError=e; if(!first){ first=e; glErrorFrames++; } diagReport("gl:"+where+":"+e,(GL_ERROR_NAMES[e]||("0x"+e.toString(16)))+" reported after "+where+"; the view may be incomplete or blank."); } return first; }
  // Extension objects belong to one context; initGLResources fetches them again from a restored one.
  let derivativesExt=gl.getExtension("OES_standard_derivatives");
  // Without OES_standard_derivatives (a WebGL 1 context may lack it) the fragment shaders compile
  // with dFdx, dFdy and fwidth defined as zero (fwidth as 1e-4, so the toon step stays a
  // smoothstep with distinct edges): geometryRoughness becomes 0, and the features that cannot
  // work without screen derivatives fall back, with one console warning: flat shading to the
  // interpolated normal, bump maps and tangent-less normal maps to the unperturbed normal, and
  // alpha hashing to the material's alpha test.
  const NO_DERIVATIVES_GLSL="#define dFdx(x) ((x)*0.0)\\n#define dFdy(x) ((x)*0.0)\\n#define fwidth(x) (abs(x)*0.0+1e-4)";
  function derivativeShader(src){ return derivativesExt?src:src.split("#extension GL_OES_standard_derivatives : enable").join(NO_DERIVATIVES_GLSL); }
  let derivativeWarningShown=false;
  function warnMissingDerivatives(){
    if(derivativesExt||derivativeWarningShown) return;
    const needs=DATA.cases.some(c=>(c.objects||[]).some(o=>o.flatShading||o.alphaHash||o.bumpScale!=null||(o.normalTexture&&!o.hasTangents)||o.clearcoatNormalTexture));
    if(!needs) return;
    derivativeWarningShown=true;
    console.warn("Diff3D viewer: this WebGL context lacks OES_standard_derivatives; flat shading, bump maps, normal maps without tangents and alpha hashing fall back to smooth, unperturbed and alpha-tested shading.");
  }
  let instancingExt=gl.getExtension("ANGLE_instanced_arrays");
  let anisotropyExt=gl.getExtension("EXT_texture_filter_anisotropic")||gl.getExtension("MOZ_EXT_texture_filter_anisotropic")||gl.getExtension("WEBKIT_EXT_texture_filter_anisotropic");
  let maxTextureAnisotropy=anisotropyExt?gl.getParameter(anisotropyExt.MAX_TEXTURE_MAX_ANISOTROPY_EXT):1;
  // WebGL 1 only guarantees 10-bit mediump floats in fragment shaders. Some
  // implementations honour that minimum, which is too coarse for interpolated
  // texture coordinates, so prefer highp wherever the context reports it.
  const FRAGMENT_PRECISION=(function(){
    const format=gl.getShaderPrecisionFormat&&gl.getShaderPrecisionFormat(gl.FRAGMENT_SHADER,gl.HIGH_FLOAT);
    return format&&format.precision>0?"precision highp float; ":"precision mediump float; ";
  })();

  const M4 = {
    ident(){ return [1,0,0,0, 0,1,0,0, 0,0,1,0, 0,0,0,1]; },
    mul(a,b){ const r=new Array(16); for(let c=0;c<4;c++) for(let row=0;row<4;row++) r[c*4+row]=a[row]*b[c*4]+a[4+row]*b[c*4+1]+a[8+row]*b[c*4+2]+a[12+row]*b[c*4+3]; return r; },
    // mul written into r[off..off+15], for per-frame products without a temporary; r must not
    // be a or b.
    mulInto(r,off,a,b){ for(let c=0;c<4;c++) for(let row=0;row<4;row++) r[off+c*4+row]=a[row]*b[c*4]+a[4+row]*b[c*4+1]+a[8+row]*b[c*4+2]+a[12+row]*b[c*4+3]; return r; },
    translate(x,y,z){ return [1,0,0,0, 0,1,0,0, 0,0,1,0, x,y,z,1]; },
    scale(x,y,z){ return [x,0,0,0, 0,y,0,0, 0,0,z,0, 0,0,0,1]; },
    quat(q){ const x=q[0],y=q[1],z=q[2],w=q[3], x2=x+x,y2=y+y,z2=z+z, xx=x*x2,xy=x*y2,xz=x*z2, yy=y*y2,yz=y*z2,zz=z*z2, wx=w*x2,wy=w*y2,wz=w*z2; return [1-(yy+zz),xy+wz,xz-wy,0, xy-wz,1-(xx+zz),yz+wx,0, xz+wy,yz-wx,1-(xx+yy),0, 0,0,0,1]; },
    // M4.mul(translate, mul(quat, scale)) in one array: the same products, without the four
    // temporaries (the zero terms of those products add exactly).
    trs(p,q,s){ const x=q[0],y=q[1],z=q[2],w=q[3], x2=x+x,y2=y+y,z2=z+z, xx=x*x2,xy=x*y2,xz=x*z2, yy=y*y2,yz=y*z2,zz=z*z2, wx=w*x2,wy=w*y2,wz=w*z2, sx=s[0],sy=s[1],sz=s[2]; return [(1-(yy+zz))*sx,(xy+wz)*sx,(xz-wy)*sx,0, (xy-wz)*sy,(1-(xx+zz))*sy,(yz+wx)*sy,0, (xz+wy)*sz,(yz-wx)*sz,(1-(xx+yy))*sz,0, p[0],p[1],p[2],1]; },
    perspective(fov, aspect, near, far){ const t=Math.tan(fov/2); const c=isFinite(far)?-(far+near)/(far-near):-1, d=isFinite(far)?-2*far*near/(far-near):-2*near; return [1/(aspect*t),0,0,0, 0,1/t,0,0, 0,0,c,-1, 0,0,d,0]; },
    orthographic(left,right,bottom,top,near,far){ const w=right-left,h=top-bottom,p=far-near,x=(right+left)/w,y=(top+bottom)/h,z=(far+near)/p; return [2/w,0,0,0, 0,2/h,0,0, 0,0,-2/p,0, -x,-y,-z,1]; },
    lookAt(eye,target,up){ const z=norm(sub(eye,target)), x=norm(cross(up,z)), y=cross(z,x); return [x[0],y[0],z[0],0, x[1],y[1],z[1],0, x[2],y[2],z[2],0, -dot(x,eye),-dot(y,eye),-dot(z,eye),1]; },
    orientation3(m){ const sx=Math.max(Math.abs(m[0]),Math.abs(m[1]),Math.abs(m[2])),sy=Math.max(Math.abs(m[4]),Math.abs(m[5]),Math.abs(m[6])),sz=Math.max(Math.abs(m[8]),Math.abs(m[9]),Math.abs(m[10])); if(sx===0||sy===0||sz===0) return 1; const a=m[0]/sx,b=m[1]/sx,c=m[2]/sx,d=m[4]/sy,e=m[5]/sy,f=m[6]/sy,g=m[8]/sz,h=m[9]/sz,i=m[10]/sz; return a*(e*i-f*h)+b*(f*g-d*i)+c*(d*h-e*g)<0?-1:1; },
    normal3(m,out=null){ const result=out||new Array(9); const scale=Math.max(Math.abs(m[0]),Math.abs(m[1]),Math.abs(m[2]),Math.abs(m[4]),Math.abs(m[5]),Math.abs(m[6]),Math.abs(m[8]),Math.abs(m[9]),Math.abs(m[10])); if(scale===0) return result.fill(0); const a=m[0]/scale,b=m[1]/scale,c=m[2]/scale,d=m[4]/scale,e=m[5]/scale,f=m[6]/scale,g=m[8]/scale,h=m[9]/scale,i=m[10]/scale; const A=e*i-f*h,B=f*g-d*i,C=d*h-e*g,D=c*h-b*i,E=a*i-c*g,F=b*g-a*h,G=b*f-c*e,H=c*d-a*f,I=a*e-b*d; const det=a*A+b*B+c*C; if(det===0) return result.fill(0); const factor=1/det/scale; result[0]=A*factor; result[1]=B*factor; result[2]=C*factor; result[3]=D*factor; result[4]=E*factor; result[5]=F*factor; result[6]=G*factor; result[7]=H*factor; result[8]=I*factor; return result; },
    inv(m){ const a00=m[0],a10=m[1],a20=m[2],a30=m[3],a01=m[4],a11=m[5],a21=m[6],a31=m[7],a02=m[8],a12=m[9],a22=m[10],a32=m[11],a03=m[12],a13=m[13],a23=m[14],a33=m[15]; const b00=a00*a11-a01*a10,b01=a00*a12-a02*a10,b02=a00*a13-a03*a10,b03=a01*a12-a02*a11,b04=a01*a13-a03*a11,b05=a02*a13-a03*a12,b06=a20*a31-a21*a30,b07=a20*a32-a22*a30,b08=a20*a33-a23*a30,b09=a21*a32-a22*a31,b10=a21*a33-a23*a31,b11=a22*a33-a23*a32; const det=b00*b11-b01*b10+b02*b09+b03*b08-b04*b07+b05*b06; if(!det) return new Array(16).fill(0); const id=1/det; return [(a11*b11-a12*b10+a13*b09)*id,(-a10*b11+a12*b08-a13*b07)*id,(a10*b10-a11*b08+a13*b06)*id,(-a10*b09+a11*b07-a12*b06)*id,(-a01*b11+a02*b10-a03*b09)*id,(a00*b11-a02*b08+a03*b07)*id,(-a00*b10+a01*b08-a03*b06)*id,(a00*b09-a01*b07+a02*b06)*id,(a31*b05-a32*b04+a33*b03)*id,(-a30*b05+a32*b02-a33*b01)*id,(a30*b04-a31*b02+a33*b00)*id,(-a30*b03+a31*b01-a32*b00)*id,(-a21*b05+a22*b04-a23*b03)*id,(a20*b05-a22*b02+a23*b01)*id,(-a20*b04+a21*b02-a23*b00)*id,(a20*b03-a21*b01+a22*b00)*id]; }
  };
  const add=(a,b)=>[a[0]+b[0],a[1]+b[1],a[2]+b[2]];
  const sub=(a,b)=>[a[0]-b[0],a[1]-b[1],a[2]-b[2]];
  const scale=(a,s)=>[a[0]*s,a[1]*s,a[2]*s];
  const dot=(a,b)=>a[0]*b[0]+a[1]*b[1]+a[2]*b[2];
  const cross=(a,b)=>[a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]];
  const norm=a=>{ const l=Math.hypot(a[0],a[1],a[2])||1; return [a[0]/l,a[1]/l,a[2]/l]; };
  const mix=(a,b,t)=>a+(b-a)*t;
  const mix3=(a,b,t)=>[mix(a[0],b[0],t),mix(a[1],b[1],t),mix(a[2],b[2],t)];
  const sub3=(a,b)=>[a[0]-b[0],a[1]-b[1],a[2]-b[2]];
  const scale3=(a,s)=>[a[0]*s,a[1]*s,a[2]*s];
  const add3=(a,b)=>[a[0]+b[0],a[1]+b[1],a[2]+b[2]];
  function catmull3(times,values,i,t,ends){ return catmullN(times,values,i,t,3,ends); }
  const scaleN=(a,s)=>a.map(v=>v*s);
  const addN=(a,b)=>a.map((v,i)=>v+b[i]);
  const mixN=(a,b,t)=>a.map((v,i)=>mix(v,b[i],t));
  const norm4=q=>{ const l=Math.hypot(q[0],q[1],q[2],q[3]); return l===0?[0,0,0,1]:[q[0]/l,q[1]/l,q[2]/l,q[3]/l]; };
  function hermiteN(p1,p2,m1,m2,u){ const u2=u*u,u3=u2*u,h00=2*u3-3*u2+1,h10=u3-2*u2+u,h01=-2*u3+3*u2,h11=u3-u2; return addN(addN(scaleN(p1,h00),scaleN(m1,h10)),addN(scaleN(p2,h01),scaleN(m2,h11))); }
  // three.js CubicInterpolant (CubicInterpolant.js intervalChanged_ and interpolate_), as Julia's
  // _cubic_interpolant_sample (controls.jl) evaluates it, in the same operation order. i is the key
  // at or before t < times[n-1]. ends = 3*start + end, each 0 for zero curvature (the interpolant
  // default), 1 for zero slope or 2 for wrap around; see cubicEndings.
  function catmullN(times,values,i,t,stride,ends){ const n=times.length, hi=i+1, t0=times[i], t1=times[hi], es=ends?(ends/3|0):0, ee=ends?ends%3:0; let ip,tp,inx,tn; if(i>0){ ip=i-1; tp=times[i-1]; } else if(es===1){ ip=hi; tp=2*t0-t1; } else if(es===2){ ip=n-2; tp=t0+times[n-2]-times[n-1]; } else { ip=hi; tp=t1; } if(hi<n-1){ inx=hi+1; tn=times[hi+1]; } else if(ee===1){ inx=hi; tn=2*t1-t0; } else if(ee===2){ inx=1; tn=t1+times[1]-times[0]; } else { inx=i; tn=t0; } const halfDt=(t1-t0)/2, wp=halfDt/(t0-tp), wn=halfDt/(tn-t1), p=(t-t0)/(t1-t0), pp=p*p, ppp=pp*p; const sp=-wp*ppp+2*wp*pp-wp*p, s0=(1+wp)*ppp+(-1.5-2*wp)*pp+(-0.5+wp)*p+1, s1=(-1-wn)*ppp+(1.5+wn)*pp+0.5*p, sn=wn*ppp-wn*pp; const out=new Array(stride); for(let k=0;k<stride;k++) out[k]=values[ip*stride+k]*sp+values[i*stride+k]*s0+values[hi*stride+k]*s1+values[inx*stride+k]*sn; return out; }
  function slerp(a,b,t){ let cos=a[0]*b[0]+a[1]*b[1]+a[2]*b[2]+a[3]*b[3]; if(cos<0){ b=[-b[0],-b[1],-b[2],-b[3]]; cos=-cos; } if(cos>=.9995){ const q=[mix(a[0],b[0],t),mix(a[1],b[1],t),mix(a[2],b[2],t),mix(a[3],b[3],t)]; const l=Math.hypot(...q)||1; return q.map(v=>v/l); } const th=Math.acos(cos), s=Math.sin(th); return [Math.sin((1-t)*th)/s*a[0]+Math.sin(t*th)/s*b[0], Math.sin((1-t)*th)/s*a[1]+Math.sin(t*th)/s*b[1], Math.sin((1-t)*th)/s*a[2]+Math.sin(t*th)/s*b[2], Math.sin((1-t)*th)/s*a[3]+Math.sin(t*th)/s*b[3]]; }

  const INSTANCING_GLSL=`attribute vec4 aInstanceMatrix0; attribute vec4 aInstanceMatrix1; attribute vec4 aInstanceMatrix2; attribute vec4 aInstanceMatrix3; attribute vec3 aInstanceColor; uniform int uUseInstancing,uUseInstanceColor; mat4 instMatrix(){ return uUseInstancing==1?mat4(aInstanceMatrix0,aInstanceMatrix1,aInstanceMatrix2,aInstanceMatrix3):mat4(1.0); } vec3 instColor(){ return uUseInstanceColor==1?aInstanceColor:vec3(1.0); } `;
  const NORMALIZE_GLSL=`vec3 safeNormal(vec3 v){ float scale=max(max(abs(v.x),abs(v.y)),abs(v.z)); return scale>0.0?normalize(v/scale):vec3(0.0); } `;
  const NORMAL_TRANSFORM_GLSL=NORMALIZE_GLSL+`float linearOrientation(mat3 m){ float sx=max(max(abs(m[0].x),abs(m[0].y)),abs(m[0].z)),sy=max(max(abs(m[1].x),abs(m[1].y)),abs(m[1].z)),sz=max(max(abs(m[2].x),abs(m[2].y)),abs(m[2].z)); if(sx==0.0||sy==0.0||sz==0.0) return 1.0; return dot(m[0]/sx,cross(m[1]/sy,m[2]/sz))<0.0?-1.0:1.0; } vec3 normalTransform(mat3 m,vec3 n){ float scale=max(max(max(abs(m[0].x),abs(m[0].y)),max(abs(m[0].z),abs(m[1].x))),max(max(abs(m[1].y),abs(m[1].z)),max(max(abs(m[2].x),abs(m[2].y)),abs(m[2].z)))); if(scale==0.0) return vec3(0.0); m=m/scale; vec3 c0=cross(m[1],m[2]),c1=cross(m[2],m[0]),c2=cross(m[0],m[1]); float determinant=dot(m[0],c0); if(determinant==0.0) return vec3(0.0); return safeNormal(mat3(c0,c1,c2)*safeNormal(n)*(determinant<0.0?-1.0:1.0)); } `;
  const MAX_BONES=64;
  const SKINNING_GLSL=`attribute vec3 aPosition; attribute vec4 aSkinIndex; attribute vec4 aSkinWeight; uniform mat4 uBindMatrix,uBindMatrixInverse; uniform int uUseSkin; uniform mat4 uBoneMatrices[64]; mat4 boneMat(float idx){ for(int i=0;i<64;i++){ if(float(i)==idx) return uBoneMatrices[i]; } return mat4(1.0); } mat4 skinMatrix(){ if(uUseSkin==0) return mat4(1.0); return aSkinWeight.x*boneMat(aSkinIndex.x)+aSkinWeight.y*boneMat(aSkinIndex.y)+aSkinWeight.z*boneMat(aSkinIndex.z)+aSkinWeight.w*boneMat(aSkinIndex.w); } vec4 skinPosition(mat4 skin){ vec4 p=vec4(aPosition,1.0); vec4 posed=uUseSkin==1?uBindMatrixInverse*(skin*(uBindMatrix*p)):p; return posed.w!=0.0?posed/posed.w:posed; } `;
  const VSH=INSTANCING_GLSL+SKINNING_GLSL+NORMAL_TRANSFORM_GLSL+`attribute vec3 aNormal; attribute vec4 aTangent; attribute vec3 aColor; attribute vec2 aUv; attribute vec2 aUv2; uniform mat4 uModel,uView,uProj; uniform mat3 uNormalMat; uniform float uFrontFaceCW; varying vec3 vNormal,vWorld,vColor; varying vec4 vTangent; varying vec2 vUv,vUv2; varying float vViewZ; void main(){ mat4 skin=skinMatrix(); mat4 inst=instMatrix(); vec4 w=uModel*(inst*skinPosition(skin)); mat3 deformation=uUseSkin==1?mat3(uBindMatrixInverse)*mat3(skin)*mat3(uBindMatrix):mat3(1.0); vec3 skinnedNormal=normalTransform(mat3(inst)*deformation,aNormal); mat3 tangentTransform=mat3(uModel)*mat3(inst)*deformation; vec3 skinnedTangent=tangentTransform*aTangent.xyz; vWorld=w.xyz; vViewZ=(uView*w).z; vUv=aUv; vUv2=aUv2; vColor=aColor*instColor(); vNormal=safeNormal(uNormalMat*skinnedNormal); vTangent=vec4(safeNormal(skinnedTangent),aTangent.w*linearOrientation(tangentTransform)*(uFrontFaceCW>0.5?-1.0:1.0)); gl_Position=uProj*uView*w; }`;
  function boneTextureShader(source){ return source
    .replace("uniform int uUseSkin; uniform mat4 uBoneMatrices[64];",
             "uniform int uUseSkin,uUseBoneTexture; uniform mat4 uBoneMatrices[64]; uniform sampler2D uBoneTexture; uniform vec2 uBoneTextureSize;")
    .replace("mat4 boneMat(float idx){ for(int i=0;i<64;i++){ if(float(i)==idx) return uBoneMatrices[i]; } return mat4(1.0); }",
             "mat4 boneMat(float idx){ if(uUseBoneTexture==1){ float j=idx*4.0; float x=mod(j,uBoneTextureSize.x); float y=floor(j/uBoneTextureSize.x); float dx=1.0/uBoneTextureSize.x; float dy=(y+0.5)/uBoneTextureSize.y; return mat4(texture2D(uBoneTexture,vec2((x+0.5)*dx,dy)),texture2D(uBoneTexture,vec2((x+1.5)*dx,dy)),texture2D(uBoneTexture,vec2((x+2.5)*dx,dy)),texture2D(uBoneTexture,vec2((x+3.5)*dx,dy))); } for(int i=0;i<64;i++){ if(float(i)==idx) return uBoneMatrices[i]; } return mat4(1.0); }");
  }
  const VSH_BONE_TEXTURE=boneTextureShader(VSH);
  // The shadow pass passes clip z and w and divides per fragment, as three.js depth.glsl.js does
  // with vHighPrecisionZW (:41, :91). A per-vertex z/w is not linear across a perspective (spot)
  // shadow camera's triangles, so interpolating it wrote depths nearer than the surface and the
  // receiver pass, which projects each fragment exactly, shadowed lit surfaces.
  const DVSH=INSTANCING_GLSL+SKINNING_GLSL+`attribute vec2 aUv; attribute vec2 aUv2; uniform mat4 uModel,uViewProj; varying vec2 vShadowZW; varying vec3 vShadowWorld; varying vec2 vShadowUv,vShadowUv2; void main(){ mat4 skin=skinMatrix(); mat4 inst=instMatrix(); vec4 world=uModel*(inst*skinPosition(skin)); vec4 clip=uViewProj*world; vShadowWorld=world.xyz; vShadowUv=aUv; vShadowUv2=aUv2; vShadowZW=clip.zw; gl_Position=clip; }`;
  const DVSH_BONE_TEXTURE=boneTextureShader(DVSH);
  const DFSH=FRAGMENT_PRECISION+`const int MAX_SHADOW_CLIP=4; const float PackUpscale=256.0/255.0; const vec3 PackFactors=vec3(16777216.0,65536.0,256.0); vec4 packDepthToRGBA(float v){ if(v>=1.0) return vec4(1.0); vec4 r=vec4(fract(v*PackFactors),v); r.yzw-=r.xyz*(1.0/256.0); return r*PackUpscale; } varying vec2 vShadowZW; varying vec3 vShadowWorld; varying vec2 vShadowUv,vShadowUv2; uniform int uShadowClipCount,uShadowMapTexCoord,uShadowAlphaTexCoord; uniform vec4 uShadowClipPlane[MAX_SHADOW_CLIP]; uniform mat3 uShadowMapMatrix,uShadowAlphaMatrix; uniform float uShadowAlphaTest,uShadowOpacity,uShadowUseMap,uShadowUseAlphaMap; uniform sampler2D uShadowColorMap,uShadowAlphaMap; bool shadowDepthClipped(vec3 p){ for(int i=0;i<MAX_SHADOW_CLIP;i++){ if(i>=uShadowClipCount) break; vec4 pl=uShadowClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; } vec2 shadowDepthUv(mat3 m,int tc){ vec2 base=tc==1?vShadowUv2:vShadowUv; vec3 uv=m*vec3(base,1.0); return uv.xy; } float shadowDepthAlpha(){ vec2 uv=shadowDepthUv(uShadowMapMatrix,uShadowMapTexCoord), auv=shadowDepthUv(uShadowAlphaMatrix,uShadowAlphaTexCoord); return uShadowOpacity*mix(1.0,texture2D(uShadowColorMap,uv).a,uShadowUseMap)*mix(1.0,texture2D(uShadowAlphaMap,auv).g,uShadowUseAlphaMap); } void shadowDepthDiscard(){ if(shadowDepthClipped(vShadowWorld)) discard; if(shadowDepthAlpha()<uShadowAlphaTest) discard; } void main(){ shadowDepthDiscard(); gl_FragColor=packDepthToRGBA(clamp(vShadowZW.x/vShadowZW.y*.5+.5,0.0,1.0)); }`;
  const PDVSH=DVSH.replace("vShadowZW=clip.zw; gl_Position=clip;","gl_Position=clip;");
  const PDVSH_BONE_TEXTURE=DVSH_BONE_TEXTURE.replace("vShadowZW=clip.zw; gl_Position=clip;","gl_Position=clip;");
  const PDFSH=FRAGMENT_PRECISION+`const int MAX_SHADOW_CLIP=4; const float PackUpscale=256.0/255.0; const vec3 PackFactors=vec3(16777216.0,65536.0,256.0); vec4 packDepthToRGBA(float v){ if(v>=1.0) return vec4(1.0); vec4 r=vec4(fract(v*PackFactors),v); r.yzw-=r.xyz*(1.0/256.0); return r*PackUpscale; } varying vec2 vShadowZW; varying vec3 vShadowWorld; varying vec2 vShadowUv,vShadowUv2; uniform vec3 uPointShadowPos; uniform float uPointShadowFar; uniform int uShadowClipCount,uShadowMapTexCoord,uShadowAlphaTexCoord; uniform vec4 uShadowClipPlane[MAX_SHADOW_CLIP]; uniform mat3 uShadowMapMatrix,uShadowAlphaMatrix; uniform float uShadowAlphaTest,uShadowOpacity,uShadowUseMap,uShadowUseAlphaMap; uniform sampler2D uShadowColorMap,uShadowAlphaMap; bool shadowDepthClipped(vec3 p){ for(int i=0;i<MAX_SHADOW_CLIP;i++){ if(i>=uShadowClipCount) break; vec4 pl=uShadowClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; } vec2 shadowDepthUv(mat3 m,int tc){ vec2 base=tc==1?vShadowUv2:vShadowUv; vec3 uv=m*vec3(base,1.0); return uv.xy; } float shadowDepthAlpha(){ vec2 uv=shadowDepthUv(uShadowMapMatrix,uShadowMapTexCoord), auv=shadowDepthUv(uShadowAlphaMatrix,uShadowAlphaTexCoord); return uShadowOpacity*mix(1.0,texture2D(uShadowColorMap,uv).a,uShadowUseMap)*mix(1.0,texture2D(uShadowAlphaMap,auv).g,uShadowUseAlphaMap); } void shadowDepthDiscard(){ if(shadowDepthClipped(vShadowWorld)) discard; if(shadowDepthAlpha()<uShadowAlphaTest) discard; } void main(){ shadowDepthDiscard(); float d=length(vShadowWorld-uPointShadowPos)/max(uPointShadowFar,0.0001); gl_FragColor=packDepthToRGBA(clamp(d,0.0,1.0)); }`;
  const FSH_EMISSIVE=`#extension GL_OES_standard_derivatives : enable
  `+FRAGMENT_PRECISION+NORMALIZE_GLSL+`
  const int MAX_DIR=4; const int MAX_POINT=4; const int MAX_SPOT=4; const int MAX_HEMI=4; const int MAX_RECT=4; const int MAX_CLIP=4; const int MAX_SHADOW=2;
  varying vec3 vNormal,vWorld,vColor; varying vec4 vTangent; varying vec2 vUv,vUv2; varying float vViewZ;
  uniform mat3 uViewNormalMat;
  uniform vec3 uColor,uCamera,uAmbientColor,uEmissive,uFogColor;
  uniform float uToneExposure;
  uniform vec3 uEnvColor[6];
  uniform vec3 uDirColor[MAX_DIR],uDirLight[MAX_DIR],uPointColor[MAX_POINT],uPointPos[MAX_POINT],uSpotColor[MAX_SPOT],uSpotPos[MAX_SPOT],uSpotDir[MAX_SPOT],uHemiSky[MAX_HEMI],uHemiGround[MAX_HEMI],uHemiDir[MAX_HEMI],uRectColor[MAX_RECT],uRectPos[MAX_RECT],uRectForward[MAX_RECT],uRectU[MAX_RECT],uRectV[MAX_RECT];
  uniform vec2 uRectSize[MAX_RECT];
  uniform mat3 uMapMatrix,uAlphaMatrix,uEmissiveMatrix,uAoMatrix,uLightMatrix,uRoughnessMatrix,uMetalnessMatrix,uNormalMatrix,uClearcoatNormalMatrix,uClearcoatMatrix,uClearcoatRoughnessMatrix,uTransmissionMatrix,uSheenRoughnessMatrix,uIridescenceMatrix,uIridescenceThicknessMatrix,uSpecularIntensityMatrix,uThicknessMatrix,uAnisotropyMatrix,uSheenColorMatrix,uSpecularColorMatrix;
  uniform mat4 uShadowMatrix[MAX_SHADOW];
  uniform mat4 uShadowPointMatrix0[6],uShadowPointMatrix1[6];
  uniform float uOpacity,uAlphaTest,uUseMap,uUseAlphaMap,uUseEmissiveMap,uUseAoMap,uUseLightMap,uUseRoughnessMap,uUseMetalnessMap,uUseNormalMap,uUseClearcoatNormalMap,uUseMatcapMap,uUseGradientMap,uUseEnvMap,uUseEnvCubeMap,uEnvMaxLod,uUsePhysicalScalarMap,uUsePhysicalScalar2Map,uUseClearcoatMap,uUseClearcoatRoughnessMap,uUseTransmissionMap,uUseSheenRoughnessMap,uUseIridescenceMap,uUseIridescenceThicknessMap,uUseSpecularIntensityMap,uUseSheenColorMap,uUseSpecularColorMap,uUseGlossinessMap,uUseThicknessMap,uUseAnisotropyMap,uEmissiveIntensity,uAoIntensity,uLightMapIntensity,uEnvMapIntensity,uNormalScale,uClearcoatNormalScale,uRoughness,uMetalness,uClearcoat,uClearcoatRoughness,uTransmission,uThickness,uAttenuationDistance,uIor,uDispersion,uSheen,uSheenRoughness,uIridescence,uIridescenceIor,uIridescenceThickness,uIridescenceThicknessMinimum,uSpecularIntensity,uAnisotropy,uAnisotropyRotation,uGlossiness,uShininess,uFogNear,uFogFar,uFogDensity,uDepthNear,uDepthFar,uToonSteps;
  uniform float uShadowBias[MAX_SHADOW],uShadowTexel[MAX_SHADOW],uShadowPointFar[MAX_SHADOW];
  uniform vec3 uSheenColor,uSpecularColor,uAttenuationColor,uShadowPointPos[MAX_SHADOW];
  uniform int uDirCount,uPointCount,uSpotCount,uHemiCount,uRectCount,uClipCount,uFogType,uToneMapping,uOutputColorSpace,uShadowCount,uMaterialMode,uDepthPacking,uDepthOrthographic,uMapTexCoord,uAlphaTexCoord,uEmissiveTexCoord,uAoTexCoord,uLightTexCoord,uRoughnessTexCoord,uMetalnessTexCoord,uNormalTexCoord,uClearcoatNormalTexCoord,uClearcoatTexCoord,uClearcoatRoughnessTexCoord,uTransmissionTexCoord,uSheenRoughnessTexCoord,uIridescenceTexCoord,uIridescenceThicknessTexCoord,uSpecularIntensityTexCoord,uThicknessTexCoord,uAnisotropyTexCoord,uSheenColorTexCoord,uSpecularColorTexCoord,uMapColorSpace,uEmissiveColorSpace,uMatcapColorSpace,uSheenColorSpace,uSpecularColorSpace,uUseTangents;
  uniform int uShadowLightIndex[MAX_SHADOW],uShadowKind[MAX_SHADOW],uShadowMode[MAX_SHADOW],uShadowPcfRadius[MAX_SHADOW];
  uniform vec4 uClipPlane[MAX_CLIP];
  uniform float uPointDistance[MAX_POINT],uPointDecay[MAX_POINT],uSpotDistance[MAX_SPOT],uSpotDecay[MAX_SPOT],uSpotConeCos[MAX_SPOT],uSpotPenumbraCos[MAX_SPOT];
  // These material families already share texture unit 5. Aliasing the sampler
  // also avoids consuming three fragment sampler declarations for one unit.
  #define uMatcapMap uRoughnessMap
  #define uGradientMap uRoughnessMap
  uniform sampler2D uMap,uAlphaMap,uEmissiveMap,uAoMap,uLightMap,uRoughnessMap,uMetalnessMap,uNormalMap,uClearcoatNormalMap,uPhysicalScalarMap,uPhysicalScalar2Map,uSheenColorMap,uSpecularColorMap,uShadowMap0,uShadowMap1;
  uniform samplerCube uEnvCubeMap;
  vec2 txUv(mat3 m, vec2 uv){ vec3 q=m*vec3(uv,1.0); return q.xy; }
  vec2 uvFor(mat3 m, int set){ return set==1?txUv(m,vUv2):txUv(m,vUv); }
  vec3 srgbToLinear(vec3 c){ return mix(c/12.92,pow((c+vec3(0.055))/1.055,vec3(2.4)),step(vec3(0.04045),c)); }
  vec4 colorTex(sampler2D tex, vec2 uv, int colorSpace){ vec4 c=texture2D(tex,uv); if(colorSpace==1) c.rgb=srgbToLinear(c.rgb); return c; }
  // three.js getDistanceAttenuation (lights_pars_begin.glsl.js:56-71), as Julia's _distance_attenuation:
  // falloff capped at 100x and the window (1-(d/cutoff)^4)^2.
  float attenuation(float dist,float maxDist,float decay){ float a=1.0/max(pow(max(dist,0.0001),decay),0.01); if(maxDist>0.0){ float r=dist/maxDist; float w=clamp(1.0-r*r*r*r,0.0,1.0); a*=w*w; } return a; }
  float spotCone(float theta,float outerCos,float innerCos){ if(innerCos<=outerCos+0.00001) return theta>=outerCos?1.0:0.0; return smoothstep(outerCos,innerCos,theta); }
  bool clipped(vec3 p){ for(int i=0;i<MAX_CLIP;i++){ if(i>=uClipCount) break; vec4 pl=uClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; }
  float fogFactor(float d){ if(uFogType==1) return smoothstep(uFogNear,uFogFar,d); if(uFogType==2){ if(uFogDensity==0.0) return 0.0; float opticalDepth=max(d,0.0)*uFogDensity; return 1.0-exp(-opticalDepth*opticalDepth); } return 0.0; }
  vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c; c*=uToneExposure; if(uToneMapping==2) c=c/(vec3(1.0)+c); else if(uToneMapping==3) c=(c*(2.51*c+0.03))/(c*(2.43*c+0.59)+0.14); return clamp(c,0.0,1.0); }
  vec3 outputColor(vec3 c){ return uOutputColorSpace==1?mix(12.92*c,1.055*pow(c,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),c)):c; } vec3 fogOutput(vec3 c,float d){ return mix(outputColor(toneMap(c)),uFogColor,fogFactor(d)); }
  vec4 packDepthToRGBA(float v){ if(v<=0.0) return vec4(0.0); if(v>=1.0) return vec4(1.0); float x=v*16777216.0; float vuf=floor(x); float af=x-vuf; x=vuf/256.0; vuf=floor(x); float bf=x-vuf; x=vuf/256.0; vuf=floor(x); float gf=x-vuf; return vec4(vuf/255.0,gf*(256.0/255.0),bf*(256.0/255.0),af); }
  vec3 packDepthToRGB(float v){ if(v<=0.0) return vec3(0.0); if(v>=1.0) return vec3(1.0); float x=v*65536.0; float vuf=floor(x); float bf=x-vuf; x=vuf/256.0; vuf=floor(x); float gf=x-vuf; return vec3(vuf/255.0,gf*(256.0/255.0),bf); }
  vec2 packDepthToRG(float v){ if(v<=0.0) return vec2(0.0); if(v>=1.0) return vec2(1.0); float x=v*256.0; float vuf=floor(x); float gf=x-vuf; return vec2(vuf/255.0,gf); }
  float viewZToPerspectiveDepth(float viewZ){ return clamp(((uDepthNear+viewZ)*uDepthFar)/((uDepthFar-uDepthNear)*viewZ),0.0,1.0); }
  float viewZToOrthographicDepth(float viewZ){ return clamp((-viewZ-uDepthNear)/(uDepthFar-uDepthNear),0.0,1.0); }
  vec4 depthColor(float viewZ){ float d=uDepthOrthographic==1?viewZToOrthographicDepth(viewZ):viewZToPerspectiveDepth(viewZ); if(uDepthPacking==1) return packDepthToRGBA(d); if(uDepthPacking==2) return vec4(packDepthToRGB(d),1.0); if(uDepthPacking==3) return vec4(packDepthToRG(d),0.0,1.0); return vec4(vec3(1.0-d),uOpacity); }
  // getGradientIrradiance (gradientmap_pars_fragment.glsl.js): the gradient map at dotNL*0.5+0.5,
  // or without one the fwidth-smoothed 0.7/1.0 step at 0.7; uToonSteps>0 is Diff3D's ceil banding.
  float toonBand(float d){ if(uMaterialMode!=3) return max(d,0.0); float coord=d*.5+.5; if(uUseGradientMap>0.5) return texture2D(uGradientMap,vec2(clamp(d*.5+.5,0.0,1.0),0.0)).r; if(uToonSteps<0.5){ float fw=fwidth(coord)*0.5; return mix(0.7,1.0,smoothstep(0.7-fw,0.7+fw,coord)); } return ceil(clamp(max(d,0.0),0.0,1.0)*uToonSteps)/uToonSteps; }
  // MeshNormalMaterial (meshnormal.glsl.js) writes the view-space normal packed as n*0.5+0.5
  // with the material opacity, and has no fog_fragment or colorspace_fragment. The shading
  // normal n is the world normal after the flat-shading, normal-map and back-face steps; the
  // view matrix is a rotation, so uViewNormalMat*n is the normal three.js builds in view space;
  // a degenerate (zero) normal packs to 0.5 grey, as render! and the 2.0 viewer write it.
  // MeshDepthMaterial (depth.glsl.js:57-80) writes depthColor() as is: BasicDepthPacking carries
  // the opacity in alpha, the RGBA packing a fourth depth byte, RGB and RG packings alpha 1.
  // normal_fragment_begin.glsl.js FLAT_SHADED: the face normal from screen-space derivatives
  // of the position, facing the viewer with no gl_FrontFacing flip.
  uniform float uFlatShading;
  vec3 mappedNormal(vec3 n, vec2 uv){ if(uUseNormalMap<0.5) return n; vec3 map=texture2D(uNormalMap,uv).xyz*2.0-1.0; map.xy*=uNormalScale; if(uUseTangents==1){ vec3 tr=vTangent.xyz-n*dot(n,vTangent.xyz); if(dot(tr,tr)>1e-8){ vec3 t=normalize(tr); vec3 b=normalize(cross(n,t)*vTangent.w); return normalize(mat3(t,b,n)*map); } } vec3 q1=dFdx(vWorld), q2=dFdy(vWorld); vec2 st1=dFdx(uv), st2=dFdy(uv); vec3 s=normalize(q1*st2.t-q2*st1.t); vec3 t=normalize(-q1*st2.s+q2*st1.s); return normalize(mat3(s,t,n)*map); }
  vec3 mappedClearcoatNormal(vec3 n, vec2 uv){ if(uUseClearcoatNormalMap<0.5) return n; vec3 map=texture2D(uClearcoatNormalMap,uv).xyz*2.0-1.0; map.xy*=uClearcoatNormalScale; if(uUseTangents==1){ vec3 tr=vTangent.xyz-n*dot(n,vTangent.xyz); if(dot(tr,tr)>1e-8){ vec3 t=normalize(tr); vec3 b=normalize(cross(n,t)*vTangent.w); return normalize(mat3(t,b,n)*map); } } vec3 q1=dFdx(vWorld), q2=dFdy(vWorld); vec2 st1=dFdx(uv), st2=dFdy(uv); vec3 s=normalize(q1*st2.t-q2*st1.t); vec3 t=normalize(-q1*st2.s+q2*st1.s); return normalize(mat3(s,t,n)*map); }
  vec3 envColor(vec3 dir,float rough){ if(uUseEnvCubeMap>0.5) return textureCube(uEnvCubeMap,dir).rgb; vec3 a=abs(dir); if(a.x>=a.y && a.x>=a.z) return dir.x>0.0?uEnvColor[0]:uEnvColor[1]; if(a.y>=a.x && a.y>=a.z) return dir.y>0.0?uEnvColor[2]:uEnvColor[3]; return dir.z>0.0?uEnvColor[4]:uEnvColor[5]; }
  float rectNode(int i){ return i==0?-0.7745967:(i==1?0.0:0.7745967); }
  float rectWeight(int i){ return i==1?0.8888889:0.5555556; }
  // An occluded sample passes no light: three.js getShadow with shadow.intensity 1
  // (shadowmap_pars_fragment.glsl.js) and Julia's _shadow_lookup (shadows.jl) both return 0.
  // Shadow depth is packed into all four 8-bit channels (packDepthToRGBA in the depth
  // programs: three.js packing.glsl.js, in its WebGL1-compatible fract form, with r186's
  // v >= 1 -> vec4(1) so the far plane reads as the cleared texel): one 8-bit
  // channel quantized depth to 1/255, coarser than the bias, and the lit ground self-shadowed.
  float unpackRGBAToDepth(vec4 v){ return dot(v,(255.0/256.0)/vec4(16777216.0,65536.0,256.0,1.0)); }
  // Packed depth cannot be filtered by the sampler (the maps use NEAREST), so the bilinear
  // depth the LINEAR 8-bit maps gave is rebuilt from the four unpacked texels; with the
  // 64-texel maps it keeps a sloped receiver's reconstructed depth close to the surface.
  float shadowDepth0(vec2 uv,vec2 texel){ vec2 t=uv/texel-0.5, i=floor(t), f=t-i, b=(i+0.5)*texel; return mix(mix(unpackRGBAToDepth(texture2D(uShadowMap0,b)),unpackRGBAToDepth(texture2D(uShadowMap0,b+vec2(texel.x,0.0))),f.x),mix(unpackRGBAToDepth(texture2D(uShadowMap0,b+vec2(0.0,texel.y))),unpackRGBAToDepth(texture2D(uShadowMap0,b+texel)),f.x),f.y); }
  float shadowDepth1(vec2 uv,vec2 texel){ vec2 t=uv/texel-0.5, i=floor(t), f=t-i, b=(i+0.5)*texel; return mix(mix(unpackRGBAToDepth(texture2D(uShadowMap1,b)),unpackRGBAToDepth(texture2D(uShadowMap1,b+vec2(texel.x,0.0))),f.x),mix(unpackRGBAToDepth(texture2D(uShadowMap1,b+vec2(0.0,texel.y))),unpackRGBAToDepth(texture2D(uShadowMap1,b+texel)),f.x),f.y); }
  float shadowSample0(vec3 p){ vec4 q=uShadowMatrix[0]*vec4(p,1.0); if(q.w<=0.0) return 1.0; vec3 ndc=q.xyz/q.w; if(abs(ndc.x)>1.0||abs(ndc.y)>1.0||ndc.z<-1.0||ndc.z>1.0) return 1.0; vec2 uv=ndc.xy*.5+.5; float current=ndc.z*.5+.5-uShadowBias[0]; int r=uShadowPcfRadius[0]; if(r<0) r=0; if(r>4) r=4; float sum=0.0,total=0.0; for(int yy=-4;yy<=4;yy++) for(int xx=-4;xx<=4;xx++){ if(xx < -r || xx > r || yy < -r || yy > r) continue; vec2 off=vec2(float(xx),float(yy))*uShadowTexel[0]; float stored=shadowDepth0(clamp(uv+off,0.0,1.0),vec2(uShadowTexel[0])); sum += current>stored ? 0.0 : 1.0; total += 1.0; } return total>0.0 ? sum/total : 1.0; }
  float shadowSample1(vec3 p){ vec4 q=uShadowMatrix[1]*vec4(p,1.0); if(q.w<=0.0) return 1.0; vec3 ndc=q.xyz/q.w; if(abs(ndc.x)>1.0||abs(ndc.y)>1.0||ndc.z<-1.0||ndc.z>1.0) return 1.0; vec2 uv=ndc.xy*.5+.5; float current=ndc.z*.5+.5-uShadowBias[1]; int r=uShadowPcfRadius[1]; if(r<0) r=0; if(r>4) r=4; float sum=0.0,total=0.0; for(int yy=-4;yy<=4;yy++) for(int xx=-4;xx<=4;xx++){ if(xx < -r || xx > r || yy < -r || yy > r) continue; vec2 off=vec2(float(xx),float(yy))*uShadowTexel[1]; float stored=shadowDepth1(clamp(uv+off,0.0,1.0),vec2(uShadowTexel[1])); sum += current>stored ? 0.0 : 1.0; total += 1.0; } return total>0.0 ? sum/total : 1.0; }
  vec2 pointAtlasOffset(int face){ if(face==0) return vec2(0.0,0.0); if(face==1) return vec2(1.0,0.0); if(face==2) return vec2(2.0,0.0); if(face==3) return vec2(3.0,0.0); if(face==4) return vec2(0.0,1.0); return vec2(1.0,1.0); }
  float pointShadowSample0(vec3 p){ vec3 rel=p-uShadowPointPos[0]; float current=length(rel)/max(uShadowPointFar[0],0.0001)-uShadowBias[0]; int r=uShadowPcfRadius[0]; if(r<0) r=0; if(r>4) r=4; for(int i=0;i<6;i++){ vec4 q=uShadowPointMatrix0[i]*vec4(p,1.0); if(q.w<=0.0) continue; vec3 ndc=q.xyz/q.w; if(abs(ndc.x)>1.0||abs(ndc.y)>1.0||ndc.z<-1.0||ndc.z>1.0) continue; vec2 uv=(ndc.xy*.5+.5+pointAtlasOffset(i))/vec2(4.0,2.0); float sum=0.0,total=0.0; for(int yy=-4;yy<=4;yy++) for(int xx=-4;xx<=4;xx++){ if(xx < -r || xx > r || yy < -r || yy > r) continue; vec2 off=vec2(float(xx)*uShadowTexel[0]*0.25,float(yy)*uShadowTexel[0]*0.5); float stored=shadowDepth0(clamp(uv+off,0.0,1.0),vec2(uShadowTexel[0]*0.25,uShadowTexel[0]*0.5)); sum += current>stored ? 0.0 : 1.0; total += 1.0; } return total>0.0 ? sum/total : 1.0; } return 1.0; }
  float pointShadowSample1(vec3 p){ vec3 rel=p-uShadowPointPos[1]; float current=length(rel)/max(uShadowPointFar[1],0.0001)-uShadowBias[1]; int r=uShadowPcfRadius[1]; if(r<0) r=0; if(r>4) r=4; for(int i=0;i<6;i++){ vec4 q=uShadowPointMatrix1[i]*vec4(p,1.0); if(q.w<=0.0) continue; vec3 ndc=q.xyz/q.w; if(abs(ndc.x)>1.0||abs(ndc.y)>1.0||ndc.z<-1.0||ndc.z>1.0) continue; vec2 uv=(ndc.xy*.5+.5+pointAtlasOffset(i))/vec2(4.0,2.0); float sum=0.0,total=0.0; for(int yy=-4;yy<=4;yy++) for(int xx=-4;xx<=4;xx++){ if(xx < -r || xx > r || yy < -r || yy > r) continue; vec2 off=vec2(float(xx)*uShadowTexel[1]*0.25,float(yy)*uShadowTexel[1]*0.5); float stored=shadowDepth1(clamp(uv+off,0.0,1.0),vec2(uShadowTexel[1]*0.25,uShadowTexel[1]*0.5)); sum += current>stored ? 0.0 : 1.0; total += 1.0; } return total>0.0 ? sum/total : 1.0; } return 1.0; }
  float shadowFor(int kind, int index, vec3 p){ float sh=1.0; if(uShadowCount>0&&uShadowKind[0]==kind&&uShadowLightIndex[0]==index) sh*=uShadowMode[0]==1?pointShadowSample0(p):shadowSample0(p); if(uShadowCount>1&&uShadowKind[1]==kind&&uShadowLightIndex[1]==index) sh*=uShadowMode[1]==1?pointShadowSample1(p):shadowSample1(p); return sh; }
  // three.js r186 BRDFs (common.glsl.js, bsdfs.glsl.js, lights_physical_pars_fragment.glsl.js,
  // iridescence_fragment.glsl.js), which Julia's shading.jl evaluates for direct light. The
  // split-sum DFG term DFG() samples the r186 16x16 dfgLUT texture (Julia's _DFG_LUT) when the
  // export has a physical material and the context a 17th texture unit for it; otherwise, with
  // every unit of the physical program in use, DFGFit stands in: a least-squares polynomial in
  // (2 roughness - 1, 2 dotNV - 1) with exp2 grazing terms, evaluated over roughness in
  // [0.0525, 1] and dotNV in [0, 1], stays within 0.031 of the LUT's x, 0.028 of its y and
  // 0.057 of x + y; the analytic DFGApprox three.js used before is up to 0.45 off in x + y.
  #define RECIPROCAL_PI 0.3183098861837907
  #define PI_ 3.141592653589793
  float pow2(float x){ return x*x; }
  vec3 pow2(vec3 x){ return x*x; }
  float sat(float x){ return clamp(x,0.0,1.0); }
  float maxc(vec3 c){ return max(max(c.x,c.y),c.z); }
  vec3 F_Schlick(vec3 f0,float f90,float dotVH){ float fr=exp2((-5.55473*dotVH-6.98316)*dotVH); return f0*(1.0-fr)+f90*fr; }
  float F_Schlick(float f0,float f90,float dotVH){ float fr=exp2((-5.55473*dotVH-6.98316)*dotVH); return f0*(1.0-fr)+f90*fr; }
  vec3 Schlick_to_F0(vec3 f,float f90,float dotVH){ float x=sat(1.0-dotVH); float x2=x*x; float x5=clamp(x*x2*x2,0.0,0.9999); return (f-vec3(f90)*x5)/(1.0-x5); }
  float V_GGX_SmithCorrelated(float alpha,float dotNL,float dotNV){ float a2=pow2(alpha); float gv=dotNL*sqrt(a2+(1.0-a2)*pow2(dotNV)); float gl=dotNV*sqrt(a2+(1.0-a2)*pow2(dotNL)); return 0.5/max(gv+gl,1e-6); }
  float D_GGX(float alpha,float dotNH){ float a2=pow2(alpha); float d=pow2(dotNH)*(a2-1.0)+1.0; return RECIPROCAL_PI*a2/pow2(d); }
  float D_Charlie(float roughness,float dotNH){ float alpha=pow2(roughness); float invAlpha=1.0/alpha; float cos2h=dotNH*dotNH; float sin2h=max(1.0-cos2h,0.0078125); return (2.0+invAlpha)*pow(sin2h,invAlpha*0.5)/(2.0*PI_); }
  float V_Neubelt(float dotNV,float dotNL){ return sat(1.0/(4.0*(dotNL+dotNV-dotNL*dotNV))); }
  float IBLSheenBRDF(float dotNV,float roughness){ float r2=roughness*roughness; float rInv=1.0/(roughness+0.1); float a=-1.9362+1.0678*roughness+0.4573*r2-0.8469*rInv; float b=-0.6014+0.5538*roughness-0.4670*r2-0.1255*rInv; return sat(exp(a*dotNV+b)); }
  vec2 DFGFit(float dotNV,float roughness){ float s=2.0*roughness-1.0, t=2.0*dotNV-1.0; vec4 b=vec4(1.0,t,t*t,exp2(-6.0*dotNV)); float e24=exp2(-24.0*dotNV); return clamp(vec2(dot(b,vec4(0.71073,0.47796,-0.31222,0.98032))-0.11295*e24,dot(b,vec4(-0.027167,0.12346,-0.13118,0.5361))-0.10163*e24)+s*(vec2(dot(b,vec4(-0.59842,0.25309,-0.11857,2.0513))-0.64314*e24,dot(b,vec4(0.032359,0.0086736,-0.028905,-0.63883))+0.26534*e24)+s*(vec2(dot(b,vec4(0.63771,-2.5069,1.6208,-6.5144))+1.0602*e24,dot(b,vec4(-0.3867,0.70825,-0.35263,2.7045))-0.70388*e24)+s*(vec2(dot(b,vec4(0.11738,0.1378,-0.17633,-0.19391))+0.34928*e24,dot(b,vec4(0.11791,-0.2732,0.16309,-0.57426))-0.071136*e24)+s*(vec2(dot(b,vec4(-0.56316,1.8899,-1.2733,5.0157))-0.89714*e24,dot(b,vec4(0.22253,-0.3898,0.17948,-1.5667))+0.55148*e24))))),0.0,1.0); }
  void computeMultiscattering(vec2 fab,vec3 Fr,float f90,inout vec3 ss,inout vec3 ms){ vec3 FssEss=Fr*fab.x+f90*fab.y; float Ess=fab.x+fab.y; float Ems=1.0-Ess; vec3 Favg=Fr+(1.0-Fr)*0.047619; vec3 Fms=FssEss*Favg/(1.0-Ems*Favg); ss+=FssEss; ms+=Fms*Ems; }
  float computeSpecularOcclusion(float dotNV,float ao,float roughness){ return sat(pow(dotNV+ao,exp2(-16.0*roughness-1.0))-1.0+ao); }
  const mat3 XYZ_TO_REC709=mat3(3.2404542,-0.9692660,0.0556434,-1.5371385,1.8760108,-0.2040259,-0.4985314,0.0415560,1.0572252);
  vec3 Fresnel0ToIor(vec3 f0){ vec3 r=sqrt(f0); return (vec3(1.0)+r)/(vec3(1.0)-r); }
  vec3 IorToFresnel0(vec3 t,float i){ return pow2((t-vec3(i))/(t+vec3(i))); }
  float IorToFresnel0(float t,float i){ return pow2((t-i)/(t+i)); }
  vec3 evalSensitivity(float OPD,vec3 shift){ float phase=2.0*PI_*OPD*1.0e-9; vec3 val=vec3(5.4856e-13,4.4201e-13,5.2481e-13); vec3 pos=vec3(1.6810e+06,1.7953e+06,2.2084e+06); vec3 var=vec3(4.3278e+09,9.3046e+09,6.6121e+09); vec3 xyz=val*sqrt(2.0*PI_*var)*cos(pos*phase+shift)*exp(-pow2(phase)*var); xyz.x+=9.7470e-14*sqrt(2.0*PI_*4.5282e+09)*cos(2.2399e+06*phase+shift[0])*exp(-4.5282e+09*pow2(phase)); xyz/=1.0685e-7; return XYZ_TO_REC709*xyz; }
  vec3 evalIridescence(float outsideIOR,float eta2,float cosTheta1,float thinFilmThickness,vec3 baseF0){ float iridescenceIOR=mix(outsideIOR,eta2,smoothstep(0.0,0.03,thinFilmThickness)); float sinTheta2Sq=pow2(outsideIOR/iridescenceIOR)*(1.0-pow2(cosTheta1)); float cosTheta2Sq=1.0-sinTheta2Sq; if(cosTheta2Sq<0.0) return vec3(1.0); float cosTheta2=sqrt(cosTheta2Sq); float R0=IorToFresnel0(iridescenceIOR,outsideIOR); float R12=F_Schlick(R0,1.0,cosTheta1); float T121=1.0-R12; float phi12=0.0; if(iridescenceIOR<outsideIOR) phi12=PI_; float phi21=PI_-phi12; vec3 baseIOR=Fresnel0ToIor(clamp(baseF0,0.0,0.9999)); vec3 R1=IorToFresnel0(baseIOR,iridescenceIOR); vec3 R23=F_Schlick(R1,1.0,cosTheta2); vec3 phi23=vec3(0.0); if(baseIOR[0]<iridescenceIOR) phi23[0]=PI_; if(baseIOR[1]<iridescenceIOR) phi23[1]=PI_; if(baseIOR[2]<iridescenceIOR) phi23[2]=PI_; float OPD=2.0*iridescenceIOR*thinFilmThickness*cosTheta2; vec3 phi=vec3(phi21)+phi23; vec3 R123=clamp(R12*R23,1e-5,0.9999); vec3 r123=sqrt(R123); vec3 Rs=pow2(T121)*R23/(vec3(1.0)-R123); vec3 I=R12+Rs; vec3 Cm=Rs-T121; for(int m=1;m<=2;++m){ Cm*=r123; vec3 Sm=2.0*evalSensitivity(float(m)*OPD,float(m)*phi); I+=Cm*Sm; } return max(I,vec3(0.0)); }
  // Material state of the fragment and the direct-light accumulators (ReflectedLight).
  vec3 gDiffuse,gSpecF0,gSpecBlended,gMultiScatter,gSheenColor,gIridFresnel,gDirectDiffuse,gDirectSpecular,gSheenDirect,gCoatDirect;
  float gF90,gAlpha,gShininess,gSheenRough,gSheenAlbedoV,gIridescence,gClearcoat,gCoatAlpha;
  vec3 halfVector(vec3 l,vec3 v){ vec3 hv=l+v; return dot(hv,hv)>1e-24?normalize(hv):v; }
  // One incident light of radiance (colour x intensity x attenuation x shadow) from
  // unit direction l: RE_Direct_Physical, RE_Direct_BlinnPhong, RE_Direct_Toon or the Lambert
  // RE_Direct by material mode.
  void directLight(vec3 l,vec3 radiance,vec3 n,vec3 v,vec3 ccN){
    float rawNL=dot(n,l), dotNL=sat(rawNL); vec3 irradiance=dotNL*radiance;
    if(uMaterialMode==3){ gDirectDiffuse+=toonBand(rawNL)*radiance*gDiffuse*RECIPROCAL_PI; return; }
    if(uMaterialMode!=0){ gDirectDiffuse+=irradiance*gDiffuse*RECIPROCAL_PI; if(uMaterialMode==7){ vec3 h=halfVector(l,v); gDirectSpecular+=irradiance*F_Schlick(gSpecF0,1.0,sat(dot(v,h)))*(0.25*RECIPROCAL_PI*(gShininess*0.5+1.0)*pow(sat(dot(n,h)),gShininess)); } return; }
    vec3 h=halfVector(l,v); float dotNV=sat(dot(n,v)), dotNH=sat(dot(n,h)), dotVH=sat(dot(v,h));
    if(gClearcoat>0.0){ float ccNL=sat(dot(ccN,l)); gCoatDirect+=ccNL*radiance*F_Schlick(vec3(0.04),1.0,dotVH)*(V_GGX_SmithCorrelated(gCoatAlpha,ccNL,sat(dot(ccN,v)))*D_GGX(gCoatAlpha,sat(dot(ccN,h)))); }
    if(maxc(gSheenColor)>0.0){ gSheenDirect+=irradiance*gSheenColor*(D_Charlie(gSheenRough,dotNH)*V_Neubelt(dotNV,dotNL)); irradiance*=1.0-maxc(gSheenColor)*max(gSheenAlbedoV,IBLSheenBRDF(dotNL,gSheenRough)); }
    vec3 F=mix(F_Schlick(gSpecBlended,gF90,dotVH),gIridFresnel,gIridescence);
    gDirectSpecular+=irradiance*F*(V_GGX_SmithCorrelated(gAlpha,dotNL,dotNV)*D_GGX(gAlpha,dotNH))*gMultiScatter;
    gDirectDiffuse+=irradiance*gDiffuse*RECIPROCAL_PI*(vec3(1.0)-F_Schlick(gSpecF0,gF90,dotVH));
  }
  vec2 DFG(float dotNV,float roughness){ return DFGFit(dotNV,roughness); }
  void main(){ if(clipped(vWorld)) discard; vec2 uv=uvFor(uMapMatrix,uMapTexCoord); vec2 alphaUv=uvFor(uAlphaMatrix,uAlphaTexCoord); vec2 emissiveUv=uvFor(uEmissiveMatrix,uEmissiveTexCoord); vec2 aoUv=uvFor(uAoMatrix,uAoTexCoord); vec2 lightUv=uvFor(uLightMatrix,uLightTexCoord); vec2 roughnessUv=uvFor(uRoughnessMatrix,uRoughnessTexCoord); vec2 metalnessUv=uvFor(uMetalnessMatrix,uMetalnessTexCoord); vec2 normalUv=uvFor(uNormalMatrix,uNormalTexCoord); vec2 clearcoatNormalUv=uvFor(uClearcoatNormalMatrix,uClearcoatNormalTexCoord); vec2 clearcoatUv=uvFor(uClearcoatMatrix,uClearcoatTexCoord); vec2 clearcoatRoughnessUv=uvFor(uClearcoatRoughnessMatrix,uClearcoatRoughnessTexCoord); vec2 transmissionUv=uvFor(uTransmissionMatrix,uTransmissionTexCoord); vec2 sheenRoughnessUv=uvFor(uSheenRoughnessMatrix,uSheenRoughnessTexCoord); vec2 iridescenceUv=uvFor(uIridescenceMatrix,uIridescenceTexCoord); vec2 iridescenceThicknessUv=uvFor(uIridescenceThicknessMatrix,uIridescenceThicknessTexCoord); vec2 specularIntensityUv=uvFor(uSpecularIntensityMatrix,uSpecularIntensityTexCoord); vec2 thicknessUv=uvFor(uThicknessMatrix,uThicknessTexCoord); vec2 anisotropyUv=uvFor(uAnisotropyMatrix,uAnisotropyTexCoord); vec2 sheenColorUv=uvFor(uSheenColorMatrix,uSheenColorTexCoord); vec2 specularColorUv=uvFor(uSpecularColorMatrix,uSpecularColorTexCoord); vec3 n=uFlatShading>0.5?normalize(cross(dFdx(vWorld),dFdy(vWorld))):safeNormal(vNormal); if(uFlatShading<0.5&&!gl_FrontFacing)n=-n; vec3 geometryN=n; n=mappedNormal(n,normalUv); vec3 clearcoatN=mappedClearcoatNormal(geometryN,clearcoatNormalUv); float viewDistance=max(-vViewZ,0.0); if(uMaterialMode==1){ vec3 vn=safeNormal(uViewNormalMat*n); gl_FragColor=vec4(vn*.5+.5,uOpacity); return; } if(uMaterialMode==2){ vec4 depthTex=mix(vec4(1.0),colorTex(uMap,uv,uMapColorSpace),uUseMap); float depthAlphaTex=mix(1.0,texture2D(uAlphaMap,alphaUv).g,uUseAlphaMap); float depthAlpha=uOpacity*depthTex.a*depthAlphaTex; if(depthAlpha<uAlphaTest) discard; gl_FragColor=depthColor(vViewZ); return; } vec3 v=normalize(uCamera-vWorld); if(uMaterialMode==4){ float f=max(dot(n,v),0.0); vec3 viewN=normalize(uViewNormalMat*n); vec3 viewDir=normalize(uViewNormalMat*v); vec3 matcapX=normalize(vec3(viewDir.z,0.0,-viewDir.x)); vec3 matcapY=cross(viewDir,matcapX); vec2 muv=clamp(vec2(dot(matcapX,viewN),dot(matcapY,viewN))*.495+vec2(.5),0.0,1.0); vec4 matcapTex=mix(vec4(1.0),colorTex(uMap,uv,uMapColorSpace),uUseMap); float matcapAlphaTex=mix(1.0,texture2D(uAlphaMap,alphaUv).g,uUseAlphaMap); float matcapAlpha=uOpacity*matcapTex.a*matcapAlphaTex; if(matcapAlpha<uAlphaTest) discard; vec3 fallback=vec3(0.35+0.65*f); vec3 mc=uColor*vColor*matcapTex.rgb*mix(fallback,colorTex(uMatcapMap,muv,uMatcapColorSpace).rgb,uUseMatcapMap); gl_FragColor=vec4(fogOutput(mc,viewDistance),matcapAlpha); return; } float glossiness=clamp(uGlossiness*mix(1.0,texture2D(uSpecularColorMap,specularColorUv).a,uUseGlossinessMap),0.0,1.0); float phongShininess=max(2.0/max(pow(max(1.0-glossiness,0.0),4.0),0.0001)-2.0,0.0001); vec4 tex=mix(vec4(1.0),colorTex(uMap,uv,uMapColorSpace),uUseMap); float alphaTex=mix(1.0,texture2D(uAlphaMap,alphaUv).g,uUseAlphaMap); float outAlpha=uOpacity*tex.a*alphaTex; if(outAlpha<uAlphaTest) discard; vec3 base=uColor*vColor*tex.rgb; float ambientOcclusion=uUseAoMap>0.5?(texture2D(uAoMap,aoUv).r-1.0)*uAoIntensity+1.0:1.0; vec3 lightMapIrradiance=uUseLightMap>0.5?texture2D(uLightMap,lightUv).rgb*uLightMapIntensity:vec3(0.0); if(uMaterialMode==5){ vec3 bc=(uUseLightMap>0.5?lightMapIrradiance*RECIPROCAL_PI:vec3(1.0))*ambientOcclusion*base; gl_FragColor=vec4(fogOutput(bc,viewDistance),outAlpha); return; } vec3 emissiveTex=mix(vec3(1.0),colorTex(uEmissiveMap,emissiveUv,uEmissiveColorSpace).rgb,uUseEmissiveMap); float rough=clamp(uRoughness*mix(1.0,texture2D(uRoughnessMap,roughnessUv).g,uUseRoughnessMap),0.0525,1.0); vec3 geometryDxy=max(abs(uViewNormalMat*dFdx(geometryN)),abs(uViewNormalMat*dFdy(geometryN))); float geometryRoughness=uMaterialMode==0?max(max(geometryDxy.x,geometryDxy.y),geometryDxy.z):0.0; rough=min(rough+geometryRoughness,1.0); float metal=clamp(uMetalness*mix(1.0,texture2D(uMetalnessMap,metalnessUv).b,uUseMetalnessMap),0.0,1.0); float clearcoatMap=uUseClearcoatMap<0.5?1.0:texture2D(uPhysicalScalarMap,clearcoatUv).r; float clearcoatRoughMap=uUseClearcoatRoughnessMap<0.5?1.0:texture2D(uPhysicalScalarMap,clearcoatRoughnessUv).g; float transmissionMap=uUseTransmissionMap<0.5?1.0:texture2D(uPhysicalScalarMap,transmissionUv).b; float sheenRoughMap=uUseSheenRoughnessMap<0.5?1.0:texture2D(uPhysicalScalarMap,sheenRoughnessUv).a; float iridescenceMap=uUseIridescenceMap<0.5?1.0:texture2D(uPhysicalScalar2Map,iridescenceUv).r; float iridThicknessMap=uUseIridescenceThicknessMap<0.5?1.0:texture2D(uPhysicalScalar2Map,iridescenceThicknessUv).g; float specIntensityMap=uUseSpecularIntensityMap<0.5?1.0:texture2D(uPhysicalScalar2Map,specularIntensityUv).b; float thicknessMap=uUseThicknessMap<0.5?1.0:texture2D(uPhysicalScalar2Map,thicknessUv).a; float anisotropyMap=uUseAnisotropyMap<0.5?1.0:texture2D(uPhysicalScalar2Map,anisotropyUv).a; float clearcoat=clamp(uClearcoat*clearcoatMap,0.0,1.0); float clearcoatRough=clamp(uClearcoatRoughness*clearcoatRoughMap,0.0,1.0); float transmission=clamp(uTransmission*transmissionMap,0.0,1.0); vec3 sheenColor=uSheenColor*mix(vec3(1.0),colorTex(uSheenColorMap,sheenColorUv,uSheenColorSpace).rgb,uUseSheenColorMap); float sheenRough=clamp(uSheenRoughness*sheenRoughMap,0.0,1.0); float iridescence=clamp(uIridescence*iridescenceMap,0.0,1.0); float iridThickness=mix(uIridescenceThicknessMinimum,uIridescenceThickness,iridThicknessMap); float specIntensity=clamp(uSpecularIntensity*specIntensityMap,0.0,1.0); vec3 specColor=uSpecularColor*mix(vec3(1.0),colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace).rgb,uUseSpecularColorMap); float anisotropy=clamp(uAnisotropy*anisotropyMap,0.0,1.0); rough=sqrt(mix(rough*rough,1.0,anisotropy*anisotropy)); bool physical=uMaterialMode==0; if(!physical){ metal=0.0; clearcoat=0.0; transmission=0.0; iridescence=0.0; } float ndv=sat(dot(n,v)); gDiffuse=physical?base*(1.0-metal):base; gSpecF0=physical?min(pow2((uIor-1.0)/(uIor+1.0))*specColor,vec3(1.0))*specIntensity:specColor; gF90=physical?mix(specIntensity,1.0,metal):1.0; gSpecBlended=mix(gSpecF0,base,metal); gAlpha=pow2(rough); gShininess=phongShininess; gSheenColor=physical?sheenColor*uSheen:vec3(0.0); gSheenRough=clamp(sheenRough,0.0001,1.0); gSheenAlbedoV=maxc(gSheenColor)>0.0?IBLSheenBRDF(ndv,gSheenRough):0.0; gClearcoat=clearcoat; gCoatAlpha=pow2(min(max(clearcoatRough,0.0525)+geometryRoughness,1.0)); gIridescence=iridThickness==0.0?0.0:iridescence; vec3 iridF0Dielectric=gSpecF0, iridF0Metallic=base; gIridFresnel=vec3(0.0); if(gIridescence>0.0){ vec3 fd=evalIridescence(1.0,uIridescenceIor,ndv,iridThickness,gSpecF0); vec3 fm=evalIridescence(1.0,uIridescenceIor,ndv,iridThickness,base); gIridFresnel=mix(fd,fm,metal); iridF0Dielectric=Schlick_to_F0(fd,1.0,ndv); iridF0Metallic=Schlick_to_F0(fm,1.0,ndv); } vec2 dfg=DFG(ndv,rough); gMultiScatter=1.0+gSpecBlended*(1.0/(dfg.x+dfg.y)-1.0); gDirectDiffuse=vec3(0.0); gDirectSpecular=vec3(0.0); gSheenDirect=vec3(0.0); gCoatDirect=vec3(0.0); vec3 irradiance=uAmbientColor+lightMapIrradiance;
    for(int i=0;i<MAX_HEMI;i++){ if(i>=uHemiCount) break; float h=clamp(dot(n,uHemiDir[i])*.5+.5,0.0,1.0); irradiance+=mix(uHemiGround[i],uHemiSky[i],h); }
    for(int i=0;i<MAX_DIR;i++){ if(i>=uDirCount) break; directLight(normalize(uDirLight[i]),uDirColor[i]*shadowFor(1,i,vWorld),n,v,clearcoatN); }
    for(int i=0;i<MAX_RECT;i++){ if(i>=uRectCount) break; float hx=max(uRectSize[i].x,0.0)*0.5; float hy=max(uRectSize[i].y,0.0)*0.5; float area=hx*hy; vec3 f=normalize(uRectForward[i]); for(int ix=0;ix<3;ix++){ for(int iy=0;iy<3;iy++){ float x=rectNode(ix), y=rectNode(iy); vec3 sp=uRectPos[i]+uRectU[i]*(hx*x)+uRectV[i]*(hy*y); vec3 lv=sp-vWorld; float dist2=max(dot(lv,lv),0.0001); vec3 l=lv*inversesqrt(dist2); float emit=max(dot(-l,f),0.0); directLight(l,uRectColor[i]*(area*rectWeight(ix)*rectWeight(iy)*emit/dist2),n,v,clearcoatN); } } }
    for(int i=0;i<MAX_POINT;i++){ if(i>=uPointCount) break; vec3 lv=uPointPos[i]-vWorld; float dist=length(lv); directLight(normalize(lv),uPointColor[i]*(attenuation(dist,uPointDistance[i],uPointDecay[i])*shadowFor(3,i,vWorld)),n,v,clearcoatN); }
    for(int i=0;i<MAX_SPOT;i++){ if(i>=uSpotCount) break; vec3 lv=uSpotPos[i]-vWorld; float dist=length(lv); float theta=dot(normalize(vWorld-uSpotPos[i]),normalize(uSpotDir[i])); directLight(normalize(lv),uSpotColor[i]*(attenuation(dist,uSpotDistance[i],uSpotDecay[i])*spotCone(theta,uSpotConeCos[i],uSpotPenumbraCos[i])*shadowFor(2,i,vWorld)),n,v,clearcoatN); }
    vec3 indirectDiffuse=vec3(0.0), indirectSpecular=vec3(0.0), sheenIndirect=vec3(0.0), coatIndirect=vec3(0.0); if(!physical) indirectDiffuse=irradiance*gDiffuse*RECIPROCAL_PI; else {   vec3 radiance=uUseEnvMap*envColor(normalize(mix(reflect(-v,n),n,pow2(rough*rough))),rough)*uEnvMapIntensity;   vec3 iblIrradiance=uUseEnvMap*PI_*envColor(n,1.0)*uEnvMapIntensity;   vec3 ssD=vec3(0.0), msD=vec3(0.0); computeMultiscattering(dfg,mix(gSpecF0,iridF0Dielectric,gIridescence),gF90,ssD,msD);   vec3 dif=irradiance*gDiffuse*RECIPROCAL_PI*(vec3(1.0)-ssD-msD);   float sheenComp=1.0-maxc(gSheenColor)*gSheenAlbedoV; if(maxc(gSheenColor)>0.0){ sheenIndirect+=irradiance*gSheenColor*gSheenAlbedoV*RECIPROCAL_PI; dif*=sheenComp; }   indirectDiffuse+=dif;   vec3 ssM=vec3(0.0), msM=vec3(0.0); computeMultiscattering(dfg,mix(base,iridF0Metallic,gIridescence),gF90,ssM,msM);   vec3 ss=mix(ssD,ssM,metal), ms=mix(msD,msM,metal); vec3 cwi=iblIrradiance*RECIPROCAL_PI;   vec3 ispec=radiance*ss+ms*cwi; vec3 idif=gDiffuse*(vec3(1.0)-ssD-msD)*cwi;   if(maxc(gSheenColor)>0.0){ sheenIndirect+=iblIrradiance*gSheenColor*gSheenAlbedoV*RECIPROCAL_PI; ispec*=sheenComp; idif*=sheenComp; }   indirectSpecular+=ispec; indirectDiffuse+=idif;   if(gClearcoat>0.0){ float ccRough=min(max(clearcoatRough,0.0525)+geometryRoughness,1.0); float ccNV=sat(dot(clearcoatN,v)); vec2 ccDfg=DFG(ccNV,ccRough); coatIndirect+=uUseEnvMap*envColor(normalize(mix(reflect(-v,clearcoatN),clearcoatN,pow2(ccRough*ccRough))),ccRough)*uEnvMapIntensity*(vec3(0.04)*ccDfg.x+ccDfg.y); }   indirectSpecular*=uUseEnvMap>0.5?computeSpecularOcclusion(ndv,ambientOcclusion,rough):1.0; } indirectDiffuse*=ambientOcclusion; coatIndirect*=ambientOcclusion; sheenIndirect*=ambientOcclusion; vec3 totalDiffuse=gDirectDiffuse+indirectDiffuse; vec3 totalSpecular=gDirectSpecular+indirectSpecular; float iorF0=pow((uIor-1.0)/(uIor+1.0),2.0); float dispersion=max(uDispersion,0.0); float halfSpread=max(uIor-1.0,0.0)*0.025*dispersion; vec3 dispersionIor=max(vec3(uIor-halfSpread,uIor,uIor+halfSpread),vec3(1.0)); vec3 dispersionF0=pow((dispersionIor-1.0)/(dispersionIor+1.0),vec3(2.0)); vec3 dispersionFresnel=dispersionF0+(vec3(1.0)-dispersionF0)*pow(1.0-ndv,5.0); if(transmission>0.0){ vec3 transmissionAtt=pow(max(base,vec3(0.0)),vec3(1.0/max(ndv,0.001))); vec3 behind=uUseEnvMap>0.5?envColor(-v,rough)*uEnvMapIntensity:irradiance*RECIPROCAL_PI; vec3 transmitted=behind*transmissionAtt*(vec3(1.0)-dispersionFresnel); totalDiffuse=mix(totalDiffuse,transmitted,transmission); } vec3 c=totalDiffuse+totalSpecular+uEmissive*emissiveTex*uEmissiveIntensity+gSheenDirect+sheenIndirect; if(gClearcoat>0.0){ vec3 Fcc=F_Schlick(vec3(0.04),1.0,sat(dot(clearcoatN,v))); c=c*(1.0-gClearcoat*Fcc)+(gCoatDirect+coatIndirect)*gClearcoat; } gl_FragColor=vec4(fogOutput(c,max(-vViewZ,0.0)),outAlpha); }`;
  const FSH_EMISSIVE_VOLUME=FSH_EMISSIVE
    .replace("float transmission=clamp(uTransmission*transmissionMap,0.0,1.0);",
             "float transmission=clamp(uTransmission*transmissionMap,0.0,1.0); float thickness=max(uThickness*thicknessMap,0.0);")
    .replace("vec3 transmissionAtt=pow(max(base,vec3(0.0)),vec3(1.0/max(ndv,0.001)));",
             "float vol=step(0.000001,thickness)*step(0.000001,uAttenuationDistance); vec3 volAtt=mix(vec3(1.0),pow(max(uAttenuationColor,vec3(0.0)),vec3(thickness/max(ndv,0.001)/max(uAttenuationDistance,0.000001))),vol); vec3 transmissionAtt=pow(max(base,vec3(0.0)),vec3(1.0/max(ndv,0.001)))*volAtt;");
  const FSH_EMISSIVE_CORE=FSH_EMISSIVE_VOLUME
    .replace(",uPhysicalScalarMap,uPhysicalScalar2Map,uSheenColorMap,uSpecularColorMap","")
    .replace("vec3 mappedClearcoatNormal(vec3 n, vec2 uv){ if(uUseClearcoatNormalMap<0.5) return n; vec3 map=texture2D(uClearcoatNormalMap,uv).xyz*2.0-1.0; map.xy*=uClearcoatNormalScale; if(uUseTangents==1){ vec3 tr=vTangent.xyz-n*dot(n,vTangent.xyz); if(dot(tr,tr)>1e-8){ vec3 t=normalize(tr); vec3 b=normalize(cross(n,t)*vTangent.w); return normalize(mat3(t,b,n)*map); } } vec3 q1=dFdx(vWorld), q2=dFdy(vWorld); vec2 st1=dFdx(uv), st2=dFdy(uv); vec3 s=normalize(q1*st2.t-q2*st1.t); vec3 t=normalize(-q1*st2.s+q2*st1.s); return normalize(mat3(s,t,n)*map); }",
             "vec3 mappedClearcoatNormal(vec3 n, vec2 uv){ return n; }")
    .replace("float clearcoatMap=uUseClearcoatMap<0.5?1.0:texture2D(uPhysicalScalarMap,clearcoatUv).r; float clearcoatRoughMap=uUseClearcoatRoughnessMap<0.5?1.0:texture2D(uPhysicalScalarMap,clearcoatRoughnessUv).g; float transmissionMap=uUseTransmissionMap<0.5?1.0:texture2D(uPhysicalScalarMap,transmissionUv).b; float sheenRoughMap=uUseSheenRoughnessMap<0.5?1.0:texture2D(uPhysicalScalarMap,sheenRoughnessUv).a; float iridescenceMap=uUseIridescenceMap<0.5?1.0:texture2D(uPhysicalScalar2Map,iridescenceUv).r; float iridThicknessMap=uUseIridescenceThicknessMap<0.5?1.0:texture2D(uPhysicalScalar2Map,iridescenceThicknessUv).g; float specIntensityMap=uUseSpecularIntensityMap<0.5?1.0:texture2D(uPhysicalScalar2Map,specularIntensityUv).b; float thicknessMap=uUseThicknessMap<0.5?1.0:texture2D(uPhysicalScalar2Map,thicknessUv).a; float anisotropyMap=uUseAnisotropyMap<0.5?1.0:texture2D(uPhysicalScalar2Map,anisotropyUv).a; float clearcoat=clamp(uClearcoat*clearcoatMap,0.0,1.0); float clearcoatRough=clamp(uClearcoatRoughness*clearcoatRoughMap,0.0,1.0); float transmission=clamp(uTransmission*transmissionMap,0.0,1.0); float thickness=max(uThickness*thicknessMap,0.0); vec3 sheenColor=uSheenColor*mix(vec3(1.0),colorTex(uSheenColorMap,sheenColorUv,uSheenColorSpace).rgb,uUseSheenColorMap); float sheenRough=clamp(uSheenRoughness*sheenRoughMap,0.0,1.0); float iridescence=clamp(uIridescence*iridescenceMap,0.0,1.0); float iridThickness=mix(uIridescenceThicknessMinimum,uIridescenceThickness,iridThicknessMap); float specIntensity=clamp(uSpecularIntensity*specIntensityMap,0.0,1.0); vec3 specColor=uSpecularColor*mix(vec3(1.0),colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace).rgb,uUseSpecularColorMap); float anisotropy=clamp(uAnisotropy*anisotropyMap,0.0,1.0); rough=sqrt(mix(rough*rough,1.0,anisotropy*anisotropy));",
             "float clearcoat=clamp(uClearcoat,0.0,1.0); float clearcoatRough=clamp(uClearcoatRoughness,0.0,1.0); float transmission=clamp(uTransmission,0.0,1.0); float thickness=max(uThickness,0.0); vec3 sheenColor=uSheenColor; float sheenRough=clamp(uSheenRoughness,0.0,1.0); float iridescence=clamp(uIridescence,0.0,1.0); float iridThickness=uIridescenceThickness; float specIntensity=clamp(uSpecularIntensity,0.0,1.0); vec3 specColor=uSpecularColor; float anisotropy=clamp(uAnisotropy,0.0,1.0); rough=sqrt(mix(rough*rough,1.0,anisotropy*anisotropy));")
    .replace("float glossiness=clamp(uGlossiness*mix(1.0,texture2D(uSpecularColorMap,specularColorUv).a,uUseGlossinessMap),0.0,1.0);",
             "float glossiness=clamp(uGlossiness,0.0,1.0);");
  const CVSH=INSTANCING_GLSL+SKINNING_GLSL+`attribute vec3 aColor; attribute float aLineDistance; uniform mat4 uModel,uView,uProj; varying vec3 vWorld,vColor; varying float vLineDistance,vViewZ; void main(){ vec4 w=uModel*(instMatrix()*skinPosition(skinMatrix())); vWorld=w.xyz; vViewZ=(uView*w).z; vColor=aColor*instColor(); vLineDistance=aLineDistance; gl_Position=uProj*uView*w; }`;
  const CVSH_BONE_TEXTURE=boneTextureShader(CVSH);
  const CFSH=FRAGMENT_PRECISION+`varying float vViewZ; const int MAX_CLIP=4; varying vec3 vWorld,vColor; varying float vLineDistance; uniform vec3 uColor,uCamera,uFogColor; uniform float uOpacity,uFogNear,uFogFar,uFogDensity,uToneExposure,uLineDashed,uDashSize,uGapSize,uDashScale; uniform int uClipCount,uFogType,uToneMapping,uOutputColorSpace; uniform vec4 uClipPlane[MAX_CLIP]; bool clipped(vec3 p){ for(int i=0;i<MAX_CLIP;i++){ if(i>=uClipCount) break; vec4 pl=uClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; } float fogFactor(float d){ if(uFogType==1) return smoothstep(uFogNear,uFogFar,d); if(uFogType==2){ if(uFogDensity==0.0) return 0.0; float opticalDepth=max(d,0.0)*uFogDensity; return 1.0-exp(-opticalDepth*opticalDepth); } return 0.0; } vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c; c*=uToneExposure; if(uToneMapping==2) c=c/(vec3(1.0)+c); else if(uToneMapping==3) c=(c*(2.51*c+0.03))/(c*(2.43*c+0.59)+0.14); return clamp(c,0.0,1.0); } vec3 outputColor(vec3 c){ return uOutputColorSpace==1?mix(12.92*c,1.055*pow(c,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),c)):c; } vec3 fogOutput(vec3 c,float d){ return mix(outputColor(toneMap(c)),uFogColor,fogFactor(d)); } void main(){ if(clipped(vWorld)) discard; if(uLineDashed>0.5){ float total=max(uDashSize+uGapSize,0.0001); if(mod(vLineDistance*max(uDashScale,0.0001),total)>uDashSize) discard; } gl_FragColor=vec4(fogOutput(uColor*vColor,max(-vViewZ,0.0)),uOpacity); }`;
  const PVSH=INSTANCING_GLSL+`attribute vec3 aPosition; attribute vec3 aColor; uniform mat4 uModel,uView,uProj; uniform float uPointSize,uPointSizeAttenuation,uPointReferenceDistance; varying vec3 vWorld,vColor; varying float vViewZ; void main(){ vec4 w=uModel*(instMatrix()*vec4(aPosition,1.0)); vec4 viewPos=uView*w; vWorld=w.xyz; vViewZ=viewPos.z; vColor=aColor*instColor(); gl_Position=uProj*viewPos; float atten=uPointSizeAttenuation<0.5?1.0:uPointReferenceDistance/max(0.000001,-viewPos.z); gl_PointSize=max(1.0,uPointSize*atten); }`;
  const PFSH=FRAGMENT_PRECISION+`varying float vViewZ; const int MAX_CLIP=4; varying vec3 vWorld,vColor; uniform vec3 uColor,uCamera,uFogColor; uniform float uOpacity,uUsePointMap,uUsePointAlphaMap,uPointAlphaTest,uFogNear,uFogFar,uFogDensity,uToneExposure; uniform int uClipCount,uFogType,uToneMapping,uOutputColorSpace,uPointColorSpace; uniform vec4 uClipPlane[MAX_CLIP]; uniform sampler2D uPointMap,uPointAlphaMap; uniform mat3 uPointMatrix,uPointAlphaMatrix; bool clipped(vec3 p){ for(int i=0;i<MAX_CLIP;i++){ if(i>=uClipCount) break; vec4 pl=uClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; } float fogFactor(float d){ if(uFogType==1) return smoothstep(uFogNear,uFogFar,d); if(uFogType==2){ if(uFogDensity==0.0) return 0.0; float opticalDepth=max(d,0.0)*uFogDensity; return 1.0-exp(-opticalDepth*opticalDepth); } return 0.0; } vec3 srgbToLinear(vec3 c){ return mix(c/12.92,pow((c+vec3(0.055))/1.055,vec3(2.4)),step(vec3(0.04045),c)); } vec4 colorTex(sampler2D tex, vec2 uv, int colorSpace){ vec4 c=texture2D(tex,uv); if(colorSpace==1) c.rgb=srgbToLinear(c.rgb); return c; } vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c; c*=uToneExposure; if(uToneMapping==2) c=c/(vec3(1.0)+c); else if(uToneMapping==3) c=(c*(2.51*c+0.03))/(c*(2.43*c+0.59)+0.14); return clamp(c,0.0,1.0); } vec3 outputColor(vec3 c){ return uOutputColorSpace==1?mix(12.92*c,1.055*pow(c,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),c)):c; } vec3 fogOutput(vec3 c,float d){ return mix(outputColor(toneMap(c)),uFogColor,fogFactor(d)); } void main(){ if(clipped(vWorld)) discard; vec2 pointCoord=vec2(gl_PointCoord.x,1.0-gl_PointCoord.y); vec2 pointUv=(uPointMatrix*vec3(pointCoord,1.0)).xy; vec2 pointAlphaUv=(uPointAlphaMatrix*vec3(pointCoord,1.0)).xy; vec4 tex=mix(vec4(1.0),colorTex(uPointMap,pointUv,uPointColorSpace),uUsePointMap); float alphaTex=uUsePointAlphaMap<0.5?1.0:texture2D(uPointAlphaMap,pointAlphaUv).g; float outAlpha=uOpacity*tex.a*alphaTex; if(outAlpha<uPointAlphaTest) discard; gl_FragColor=vec4(fogOutput(uColor*vColor*tex.rgb,max(-vViewZ,0.0)),outAlpha); }`;
  const SVSH=`attribute vec3 aPosition; attribute vec3 aColor; attribute vec2 aUv; uniform mat4 uModel,uView,uProj; uniform vec3 uCameraRight,uCameraUp; uniform vec2 uSpriteCenter; uniform float uSpriteRotation,uSpriteSizeAttenuation; varying vec3 vWorld,vColor; varying vec2 vUv; varying float vViewZ; void main(){ vec3 center=uModel[3].xyz; float sx=length(uModel[0].xyz); float sy=length(uModel[1].xyz); vec2 p=(aPosition.xy-uSpriteCenter)*vec2(sx,sy); float c=cos(uSpriteRotation), s=sin(uSpriteRotation); p=vec2(c*p.x-s*p.y,s*p.x+c*p.y); vec4 cv=uView*vec4(center,1.0); float atten=mix(max(0.0001,-cv.z),1.0,uSpriteSizeAttenuation); vec3 w=center+uCameraRight*p.x*atten+uCameraUp*p.y*atten; vWorld=w; vViewZ=(uView*vec4(w,1.0)).z; vColor=aColor; vUv=aUv; gl_Position=uProj*uView*vec4(w,1.0); }`;
  const SFSH=FRAGMENT_PRECISION+`varying float vViewZ; const int MAX_CLIP=4; varying vec3 vWorld,vColor; varying vec2 vUv; uniform vec3 uColor,uCamera,uFogColor; uniform float uOpacity,uUseSpriteMap,uUseSpriteAlphaMap,uSpriteAlphaTest,uFogNear,uFogFar,uFogDensity,uToneExposure; uniform int uClipCount,uFogType,uToneMapping,uOutputColorSpace,uSpriteColorSpace; uniform vec4 uClipPlane[MAX_CLIP]; uniform sampler2D uSpriteMap,uSpriteAlphaMap; uniform mat3 uSpriteMatrix,uSpriteAlphaMatrix; bool clipped(vec3 p){ for(int i=0;i<MAX_CLIP;i++){ if(i>=uClipCount) break; vec4 pl=uClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; } float fogFactor(float d){ if(uFogType==1) return smoothstep(uFogNear,uFogFar,d); if(uFogType==2){ if(uFogDensity==0.0) return 0.0; float opticalDepth=max(d,0.0)*uFogDensity; return 1.0-exp(-opticalDepth*opticalDepth); } return 0.0; } vec3 srgbToLinear(vec3 c){ return mix(c/12.92,pow((c+vec3(0.055))/1.055,vec3(2.4)),step(vec3(0.04045),c)); } vec4 colorTex(sampler2D tex, vec2 uv, int colorSpace){ vec4 c=texture2D(tex,uv); if(colorSpace==1) c.rgb=srgbToLinear(c.rgb); return c; } vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c; c*=uToneExposure; if(uToneMapping==2) c=c/(vec3(1.0)+c); else if(uToneMapping==3) c=(c*(2.51*c+0.03))/(c*(2.43*c+0.59)+0.14); return clamp(c,0.0,1.0); } vec3 outputColor(vec3 c){ return uOutputColorSpace==1?mix(12.92*c,1.055*pow(c,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),c)):c; } vec3 fogOutput(vec3 c,float d){ return mix(outputColor(toneMap(c)),uFogColor,fogFactor(d)); } void main(){ if(clipped(vWorld)) discard; vec2 spriteUv=(uSpriteMatrix*vec3(vUv,1.0)).xy; vec2 spriteAlphaUv=(uSpriteAlphaMatrix*vec3(vUv,1.0)).xy; vec4 tex=mix(vec4(1.0),colorTex(uSpriteMap,spriteUv,uSpriteColorSpace),uUseSpriteMap); float alphaTex=uUseSpriteAlphaMap<0.5?1.0:texture2D(uSpriteAlphaMap,spriteAlphaUv).g; float outAlpha=uOpacity*tex.a*alphaTex; if(outAlpha<uSpriteAlphaTest) discard; vec3 base=uColor*vColor*tex.rgb; gl_FragColor=vec4(fogOutput(base,max(-vViewZ,0.0)),outAlpha); }`;
  // Programs are linked and inspected once, as three.js WebGLProgram.js does: both stages are
  // compiled and attached, the program is linked, and LINK_STATUS is read once (:841-861, :879).
  // A failed link reports the program log and each stage's log with the failing source lines
  // (getShaderErrors and handleSource, :58-80 and :15-32). A context lost at any stage throws an
  // error tagged contextLost, so the rebuild path waits for the restore instead of reporting a
  // shader fault. Both stages are then deleted without detaching (:946-951) and the program's
  // active uniforms and attributes are enumerated exactly once (WebGLUniforms.js:1109-1123,
  // WebGLProgram.js:178-206). The table holds only locations the driver returned for names the
  // program really uses, with their GL types: a draw never queries the driver, a null or -1 is
  // never stored for an active name, and any other name is inactive, so writing it is a no-op
  // (WebGLUniforms.js:1152-1158).
  const programInfo=new WeakMap();
  let programSerial=0;
  function contextLostError(during){ const err=new Error("WebGL context lost during "+during); err.contextLost=true; return err; }
  // Most of these shaders are single long lines, so an excerpt shows at most EXCERPT_CHARS of a
  // line (a display bound only), centred on the first token the log quotes when it is there.
  const EXCERPT_CHARS=160;
  function excerptLine(text,token){ if(text.length<=EXCERPT_CHARS) return text; const at=token?text.indexOf(token):-1, start=at<0?0:Math.max(0,Math.min(at-(EXCERPT_CHARS>>1),text.length-EXCERPT_CHARS)); return (start>0?"...":"")+text.slice(start,start+EXCERPT_CHARS)+(start+EXCERPT_CHARS<text.length?"...":""); }
  function shaderSourceExcerpt(source,line,token){ const lines=source.split("\\n"), out=[]; for(let i=Math.max(line-6,0);i<Math.min(line+6,lines.length);i++) out.push((i+1===line?"> ":"  ")+(i+1)+": "+excerptLine(lines[i],i+1===line?token:"")); return out.join("\\n"); }
  function shaderStageReport(stage,s,source){ const compiled=gl.getShaderParameter(s,gl.COMPILE_STATUS)===true, log=(gl.getShaderInfoLog(s)||"").trim(); if(compiled&&log==="") return ""; const line=/ERROR: 0:(\\d+)/.exec(log), token=/'([^']+)'/.exec(log); return stage+" shader "+(compiled?"log":"did not compile")+": "+(log||"(empty log)")+(line?"\\n"+shaderSourceExcerpt(source,Number(line[1]),token?token[1]:""):""); }
  function attributeLocationSize(type){ return type===gl.FLOAT_MAT4?4:(type===gl.FLOAT_MAT3?3:(type===gl.FLOAT_MAT2?2:1)); }
  function program(vs,fs){
    fs=derivativeShader(fs);
    const p=gl.createProgram(), v=gl.createShader(gl.VERTEX_SHADER), f=gl.createShader(gl.FRAGMENT_SHADER);
    if(!p||!v||!f) throw contextLostError("program creation");
    gl.shaderSource(v,vs); gl.compileShader(v); gl.shaderSource(f,fs); gl.compileShader(f);
    gl.attachShader(p,v); gl.attachShader(p,f);
    // Attribute 0 must be an enabled array in every draw: three.js binds position there to avoid
    // the penalty of a draw whose attribute 0 is disabled (WebGLProgram.js:847-858). Every viewer
    // program declares aPosition; binding a name a program does not declare is a no-op.
    gl.bindAttribLocation(p,0,"aPosition");
    gl.linkProgram(p);
    if(gl.getProgramParameter(p,gl.LINK_STATUS)!==true){
      const lost=gl.isContextLost(), report=lost?"":["program link failed: "+((gl.getProgramInfoLog(p)||"").trim()||"(empty log)"),shaderStageReport("vertex",v,vs),shaderStageReport("fragment",f,fs)].filter(part=>part!=="").join("\\n");
      gl.deleteProgram(p); gl.deleteShader(v); gl.deleteShader(f);
      throw lost?contextLostError("program link"):new Error(report);
    }
    const info={id:++programSerial, uniforms:new Map(), attributes:new Map(), unlocatable:[], inactiveUniforms:new Set(), inactiveAttributes:new Set(), log:{program:(gl.getProgramInfoLog(p)||"").trim(), vertex:(gl.getShaderInfoLog(v)||"").trim(), fragment:(gl.getShaderInfoLog(f)||"").trim()}};
    gl.deleteShader(v); gl.deleteShader(f);
    const uniformCount=gl.getProgramParameter(p,gl.ACTIVE_UNIFORMS), attributeCount=gl.getProgramParameter(p,gl.ACTIVE_ATTRIBUTES);
    for(let i=0;i<uniformCount;i++){
      const active=gl.getActiveUniform(p,i);
      if(!active) throw gl.isContextLost()?contextLostError("uniform enumeration"):new Error("getActiveUniform returned null for active uniform "+i);
      const loc=gl.getUniformLocation(p,active.name);
      if(loc===null){ if(gl.isContextLost()) throw contextLostError("uniform enumeration"); info.unlocatable.push(active.name); continue; }
      // WebGL names an active array "x[0]", and getUniformLocation accepts the bare "x" as well.
      const array=active.name.endsWith("[0]"), entry={name:active.name,location:loc,type:active.type,size:active.size,array:array};
      info.uniforms.set(active.name,entry);
      if(array) info.uniforms.set(active.name.slice(0,-3),entry);
    }
    for(let i=0;i<attributeCount;i++){
      const active=gl.getActiveAttrib(p,i);
      if(!active) throw gl.isContextLost()?contextLostError("attribute enumeration"):new Error("getActiveAttrib returned null for active attribute "+i);
      const loc=gl.getAttribLocation(p,active.name);
      if(loc<0){ if(gl.isContextLost()) throw contextLostError("attribute enumeration"); info.unlocatable.push(active.name); continue; }
      info.attributes.set(active.name,{name:active.name,location:loc,type:active.type,size:active.size,locationSize:attributeLocationSize(active.type)});
    }
    // A loss during inspection leaves counts of null and names unanswered: never keep such a table.
    if(gl.isContextLost()) throw contextLostError("program inspection");
    if(info.unlocatable.length) console.warn("Diff3D: program "+info.id+" has active names without a location: "+info.unlocatable.join(", "));
    programInfo.set(p,info);
    return p;
  }
  function linkedProgramInfo(p){ const info=programInfo.get(p); if(info===undefined) throw new Error("program was not linked by program()"); return info; }
  function uniformEntry(p,name){
    const info=linkedProgramInfo(p), entry=info.uniforms.get(name);
    if(entry!==undefined) return entry;
    if(info.inactiveUniforms.has(name)) return null;
    // A later element "x[k]" of an active array is resolved once, then kept like the rest.
    const open=name.lastIndexOf("["), base=open>0&&name.endsWith("]")?info.uniforms.get(name.slice(0,open)):undefined, index=base&&base.array?Number(name.slice(open+1,-1)):NaN;
    if(Number.isInteger(index)&&index>0&&index<base.size){ const loc=gl.getUniformLocation(p,name); if(loc!==null){ const element={name:name,location:loc,type:base.type,size:base.size-index,array:true,base:base}; info.uniforms.set(name,element); return element; } if(gl.isContextLost()) return null; }
    info.inactiveUniforms.add(name);
    return null;
  }
  function uniformLocation(p,name){ const entry=uniformEntry(p,name); return entry?entry.location:null; }
  function attributeLocation(p,name){ const info=linkedProgramInfo(p), entry=info.attributes.get(name); if(entry!==undefined) return entry.location; info.inactiveAttributes.add(name); return -1; }
  // Every uniform write goes through the program's table. The call site names the GLSL type
  // family it writes, which picks the GL entry point, and the active type must agree: three.js
  // derives the entry point from the active type instead (WebGLUniforms.js:973-1004), which would
  // silently truncate a float written to a uniform whose declaration became an int. What WebGL
  // would drop with only an error code, leaving the old value or the zero default behind, is
  // thrown instead: a type the kind cannot write, no components, a partial element, or several
  // elements for a non-array. Extra elements for an array stay legal: GL ignores them, and an
  // implementation may report a shorter active array than the declared one. As in three.js
  // (WebGLUniforms.js setValueV1f..setValueM4), each entry keeps the last value written and a
  // write of the same value issues no GL call; the copy is also the upload buffer, so a write
  // allocates nothing. A later element "x[k]" shares storage with "x", so writing it drops the
  // copy kept for "x".
  const UNIFORM_FLOAT={label:"float",width:1,integer:false,types:[gl.FLOAT,gl.BOOL],one:(l,v)=>gl.uniform1f(l,v),many:(l,v)=>gl.uniform1fv(l,v)};
  const UNIFORM_INT={label:"int",width:1,integer:true,types:[gl.INT,gl.BOOL,gl.SAMPLER_2D,gl.SAMPLER_CUBE],one:(l,v)=>gl.uniform1i(l,v),many:(l,v)=>gl.uniform1iv(l,v)};
  const UNIFORM_VEC2={label:"vec2",width:2,integer:false,types:[gl.FLOAT_VEC2,gl.BOOL_VEC2],one:null,many:(l,v)=>gl.uniform2fv(l,v)};
  const UNIFORM_VEC3={label:"vec3",width:3,integer:false,types:[gl.FLOAT_VEC3,gl.BOOL_VEC3],one:null,many:(l,v)=>gl.uniform3fv(l,v)};
  const UNIFORM_VEC4={label:"vec4",width:4,integer:false,types:[gl.FLOAT_VEC4,gl.BOOL_VEC4],one:null,many:(l,v)=>gl.uniform4fv(l,v)};
  const UNIFORM_MAT3={label:"mat3",width:9,integer:false,types:[gl.FLOAT_MAT3],one:null,many:(l,v)=>gl.uniformMatrix3fv(l,false,v)};
  const UNIFORM_MAT4={label:"mat4",width:16,integer:false,types:[gl.FLOAT_MAT4],one:null,many:(l,v)=>gl.uniformMatrix4fv(l,false,v)};
  // Marks a uniform the draw cannot do without. checkProgramInterfaces has proved it active in
  // every viewer program, so a miss here is a misspelt name or a program that check does not cover.
  const REQUIRED=true;
  // A write through an element alias ("x[k]") leaves its base's cached copy stale. Filling the
  // copy with NaN, which equals nothing, makes the base's next write upload every element while
  // keeping its buffers, where dropping the copy reallocated them on every such write.
  function staleUniform(b){ if(b.exact) b.exact.fill(NaN); }
  function writeUniform(p,name,kind,value,required){
    if(p===UNIFORM_RECORDER){ recordUniform(name,value); return; }
    const u=uniformEntry(p,name);
    if(!u){ if(required&&!gl.isContextLost()) throw new Error("required uniform "+name+" is not active in the bound program"); return; }
    if(u.kind!==kind){ if(!kind.types.includes(u.type)) throw new Error("uniform "+name+" has GL type 0x"+u.type.toString(16)+" and cannot be written as "+kind.label); u.kind=kind; }
    if(typeof value==="number"||typeof value==="boolean"){
      if(!kind.one) throw new Error("uniform "+name+" is a "+kind.label+" and was given a single number");
      if(u.base){ u.base.value=undefined; staleUniform(u.base); }
      else if(u.value===value) return;
      kind.one(u.location,value); u.value=value; u.exact=null; return;
    }
    const n=value!=null&&typeof value.length==="number"?value.length:0;
    if(n<kind.width||n%kind.width!==0||(!u.array&&n!==kind.width)) throw new Error("uniform "+name+" needs "+(u.array?"whole ":"exactly one ")+kind.label+" ("+kind.width+" components), got "+n);
    let exact=u.exact, i=0;
    const reusable=!!exact&&exact.length===n&&u.valuesKind===kind;
    if(u.base){ u.base.value=undefined; staleUniform(u.base); }
    else if(reusable){ while(i<n&&exact[i]===value[i]) i++; if(i===n) return; }
    if(!reusable){ exact=u.exact=new Array(n); u.values=kind.integer?new Int32Array(n):new Float32Array(n); u.valuesKind=kind; i=0; }
    const values=u.values;
    for(;i<n;i++){ const v=value[i]; exact[i]=v; values[i]=v; }
    u.value=undefined;
    kind.many(u.location,values);
  }
  // A draw that cannot write these shows nothing and raises no GL error: GL leaves a never-written
  // uniform at zero, a zero matrix collapses every vertex and a zero uOpacity is invisible.
  // three.js skips a name its program lacks (WebGLUniforms.js:1152-1158); for these few names a
  // miss means a broken shader or source rewrite, so every program is checked when it is linked
  // and the viewer fails loudly instead of drawing nothing.
  function requireUniforms(programs,names){ for(const [label,p] of Object.entries(programs)){ const info=linkedProgramInfo(p), missing=names.filter(name=>!info.uniforms.has(name)); if(!info.attributes.has("aPosition")) missing.push("aPosition"); if(missing.length) throw new Error("shader program "+label+" has no active "+missing.join(", ")+" (it reports "+new Set(info.uniforms.values()).size+" active uniforms)"); } }
  const maxTextureUnits=gl.getParameter(gl.MAX_TEXTURE_IMAGE_UNITS) || 8;
  const maxCombinedTextureUnits=gl.getParameter(gl.MAX_COMBINED_TEXTURE_IMAGE_UNITS) || maxTextureUnits;
  const vertexTextureUnits=gl.getParameter(gl.MAX_VERTEX_TEXTURE_IMAGE_UNITS) || 0;
  const lineWidthRange=gl.getParameter(gl.ALIASED_LINE_WIDTH_RANGE)||[1,1];
  let floatTextureExt=gl.getExtension("OES_texture_float");
  let textureLodExt=gl.getExtension("EXT_shader_texture_lod");
  const boneTextureUnit=13;
  const envCubeTextureUnit=14;
  const clearcoatNormalTextureUnit=15;
  const usesClearcoatNormal=(DATA.cases||[]).some(c=>(c.objects||[]).some(o=>!!o.clearcoatNormalTexture));
  const clearcoatNormalTexturesEnabled=usesClearcoatNormal&&maxTextureUnits>clearcoatNormalTextureUnit&&maxCombinedTextureUnits>clearcoatNormalTextureUnit;
  const shadowTextureUnits=usesClearcoatNormal&&clearcoatNormalTexturesEnabled?[12]:[12,15];
  const boneTexturesEnabled=!!floatTextureExt&&vertexTextureUnits>0&&maxCombinedTextureUnits>boneTextureUnit;
  const cubeTexturesEnabled=maxTextureUnits>envCubeTextureUnit&&maxCombinedTextureUnits>envCubeTextureUnit;
  // Full physical materials declare 15 sampler2D uniforms plus the optional env cube sampler.
  const fullPhysicalSamplerCount=15+(cubeTexturesEnabled?1:0);
  const physicalTexturesEnabled=maxTextureUnits>=fullPhysicalSamplerCount&&maxCombinedTextureUnits>=fullPhysicalSamplerCount;
  const meshFragmentShader=physicalTexturesEnabled?FSH_EMISSIVE_VOLUME:FSH_EMISSIVE_CORE;
  const meshFragmentShaderCubeLod=(cubeTexturesEnabled&&textureLodExt)?meshFragmentShader
    .replace("#extension GL_OES_standard_derivatives : enable\\n  precision",
             "#extension GL_OES_standard_derivatives : enable\\n#extension GL_EXT_shader_texture_lod : enable\\n  precision")
    .replace("return textureCube(uEnvCubeMap,dir).rgb;",
             "return textureCubeLodEXT(uEnvCubeMap,dir,clamp(rough,0.0,1.0)*uEnvMaxLod).rgb;")
    :meshFragmentShader;
  const meshFragmentShaderRuntime=cubeTexturesEnabled?meshFragmentShaderCubeLod:meshFragmentShaderCubeLod.replace(/\\n  uniform samplerCube uEnvCubeMap;/,"").replace("vec3 envColor(vec3 dir,float rough){ if(uUseEnvCubeMap>0.5) return textureCube(uEnvCubeMap,dir).rgb; ","vec3 envColor(vec3 dir,float rough){ ");
  // Colour programs end in three.js's opaque_fragment step: the material's main runs unchanged,
  // discards included, and an opaque draw then writes alpha 1 (opaque_fragment.glsl.js:2-4).
  function opaqueOutput(source){ return source.replace("void main(){","uniform float uOpaque; void shadeFragment(){")+" void main(){ shadeFragment(); if(uOpaque>0.5) gl_FragColor.a=1.0; }"; }
  const meshColorShader=opaqueOutput(meshFragmentShaderRuntime), lineColorShader=opaqueOutput(CFSH), pointColorShader=opaqueOutput(PFSH), spriteColorShader=opaqueOutput(SFSH);
  // The mesh shader was built for this context's texture-LOD support; a restored context must match.
  const builtWithTextureLod=!!(cubeTexturesEnabled&&textureLodExt);
  let meshProgram=null, meshSkinProgram=null, meshBoneProgram=null, colorProgram=null, colorSkinProgram=null, colorBoneProgram=null, pointProgram=null, spriteProgram=null, depthProgram=null, depthSkinProgram=null, depthBoneProgram=null, pointDepthProgram=null, pointDepthSkinProgram=null, pointDepthBoneProgram=null;
  // As three.js compiles a program per feature set (WebGLPrograms.getParameters: skinning,
  // :190-200), only the programs that draw uniform-skinned objects declare the 64-matrix bone
  // array; the rest declare one matrix, which keeps every draw's vertex uniform block small.
  // Bone-texture programs read the texture for every object they draw (uUseBoneTexture is 1).
  function singleBoneShader(source){ return source.replace("uniform mat4 uBoneMatrices[64];","uniform mat4 uBoneMatrices[1];").replace("for(int i=0;i<64;i++){ if(float(i)==idx) return uBoneMatrices[i]; }","for(int i=0;i<1;i++){ if(float(i)==idx) return uBoneMatrices[i]; }"); }
  function skinProgramFor(o,plain,uniformSkin,textureSkin){ return o.textureSkin?textureSkin:(o.shaderSkin?uniformSkin:plain); }
  // Links every viewer program, at start-up and again after a restore, when every program of the
  // lost context is dead (three.js builds a new program cache in initGLContext, WebGLRenderer.js:473).
  function initGLPrograms(){
    const uniformSkin=DATA.cases.some(c=>c.objects.some(o=>o.shaderSkin)), textureSkin=boneTexturesEnabled&&DATA.cases.some(c=>c.objects.some(o=>o.textureSkin));
    meshProgram=program(singleBoneShader(VSH),meshColorShader), meshSkinProgram=uniformSkin?program(VSH,meshColorShader):meshProgram, meshBoneProgram=textureSkin?program(singleBoneShader(VSH_BONE_TEXTURE),meshColorShader):meshProgram, colorProgram=program(singleBoneShader(CVSH),lineColorShader), colorSkinProgram=uniformSkin?program(CVSH,lineColorShader):colorProgram, colorBoneProgram=textureSkin?program(singleBoneShader(CVSH_BONE_TEXTURE),lineColorShader):colorProgram, pointProgram=program(PVSH,pointColorShader), spriteProgram=program(SVSH,spriteColorShader), depthProgram=program(singleBoneShader(DVSH),DFSH), depthSkinProgram=uniformSkin?program(DVSH,DFSH):depthProgram, depthBoneProgram=textureSkin?program(singleBoneShader(DVSH_BONE_TEXTURE),DFSH):depthProgram, pointDepthProgram=program(singleBoneShader(PDVSH),PDFSH), pointDepthSkinProgram=uniformSkin?program(PDVSH,PDFSH):pointDepthProgram, pointDepthBoneProgram=textureSkin?program(singleBoneShader(PDVSH_BONE_TEXTURE),PDFSH):pointDepthProgram;
    checkProgramInterfaces();
  }
  function checkProgramInterfaces(){
    requireUniforms({meshProgram,meshSkinProgram,meshBoneProgram,colorProgram,colorSkinProgram,colorBoneProgram,pointProgram,spriteProgram},["uModel","uView","uProj","uColor","uOpacity","uOpaque"]);
    requireUniforms({depthProgram,depthSkinProgram,depthBoneProgram,pointDepthProgram,pointDepthSkinProgram,pointDepthBoneProgram},["uModel","uViewProj"]);
    requireUniforms({pointDepthProgram,pointDepthSkinProgram,pointDepthBoneProgram},["uPointShadowPos","uPointShadowFar"]);
  }
  function buf(data,target=gl.ARRAY_BUFFER,ctor=Float32Array,usage=gl.STATIC_DRAW){ const b=gl.createBuffer(); gl.bindBuffer(target,b); gl.bufferData(target,new ctor(data),usage); return b; }
  // three.js WebGLBindingStates records which attribute arrays are enabled and the divisor each
  // carries, re-declares the arrays a draw uses and disables every other one before it draws
  // (initAttributes, enableAttributeAndDivisor and disableUnusedAttributes, :241-299, called at
  // :317 and :482). WebGL 1 without vertex array objects shares one attribute state between all
  // programs, so the same pass runs before every draw here: an array enabled for one program
  // would otherwise stay enabled, with a buffer too short for the next program's draw, and a
  // divisor set for one program would stay on a location another program uses per vertex. Unlike
  // three.js, an array the draw does not use also has its divisor reset to 0.
  let maxVertexAttribs=0, newAttribs=null, enabledAttribs=null, attribDivisors=null;
  function initAttribTracker(){ const n=gl.getParameter(gl.MAX_VERTEX_ATTRIBS); if(!(n>0)) throw gl.isContextLost()?contextLostError("attribute limits"):new Error("MAX_VERTEX_ATTRIBS is not positive"); maxVertexAttribs=n; newAttribs=new Uint8Array(n); enabledAttribs=new Uint8Array(n); attribDivisors=new Uint32Array(n); }
  function setAttribDivisor(loc,divisor){ const d=instancingExt?divisor:0; if(attribDivisors[loc]===d) return; if(instancingExt) instancingExt.vertexAttribDivisorANGLE(loc,d); attribDivisors[loc]=d; }
  function initAttribs(){ newAttribs.fill(0); }
  function enableAttribAt(loc,divisor){ if(loc<0||loc>=maxVertexAttribs) return; newAttribs[loc]=1; if(!enabledAttribs[loc]){ gl.enableVertexAttribArray(loc); enabledAttribs[loc]=1; } setAttribDivisor(loc,divisor); }
  function disableAttribAt(loc){ if(loc<0||loc>=maxVertexAttribs) return; newAttribs[loc]=0; if(enabledAttribs[loc]){ gl.disableVertexAttribArray(loc); enabledAttribs[loc]=0; } setAttribDivisor(loc,0); }
  function disableUnusedAttribs(){ for(let i=0;i<maxVertexAttribs;i++){ if(newAttribs[i]) continue; if(enabledAttribs[i]){ gl.disableVertexAttribArray(i); enabledAttribs[i]=0; } setAttribDivisor(i,0); } }
  // Code that drives attributes directly (the diagnostics' probe draws) calls this before it
  // returns: every array is disabled, every divisor is 0, and the tracker records exactly that.
  function resetAttribState(){ for(let i=0;i<maxVertexAttribs;i++){ gl.disableVertexAttribArray(i); if(instancingExt) instancingExt.vertexAttribDivisorANGLE(i,0); newAttribs[i]=0; enabledAttribs[i]=0; attribDivisors[i]=0; } }
  function isPow2(v){ return (v & (v - 1)) === 0; }
  function wrapMode(v){ return v==="mirror"?gl.MIRRORED_REPEAT:(v==="clamp"?gl.CLAMP_TO_EDGE:gl.REPEAT); }
  function magFilterMode(v){ return v==="nearest"?gl.NEAREST:gl.LINEAR; }
  function minFilterMode(v,pot){
    if(v==="nearest") return gl.NEAREST;
    if(v==="linear"||v==="bilinear") return gl.LINEAR;
    if(!pot) return v&&v.indexOf("nearest")===0?gl.NEAREST:gl.LINEAR;
    if(v==="nearest_mipmap_nearest") return gl.NEAREST_MIPMAP_NEAREST;
    if(v==="nearest_mipmap_linear") return gl.NEAREST_MIPMAP_LINEAR;
    if(v==="linear_mipmap_nearest") return gl.LINEAR_MIPMAP_NEAREST;
    return gl.LINEAR_MIPMAP_LINEAR;
  }
  function usesMipmaps(v){ return !!v&&v.indexOf("mipmap")>=0; }
  function applyAnisotropy(target,t){
    if(!anisotropyExt) return;
    const a=Math.max(1,Math.min(maxTextureAnisotropy,Number(t.maxAnisotropy||1)));
    if(a>1) gl.texParameterf(target,anisotropyExt.TEXTURE_MAX_ANISOTROPY_EXT,a);
  }
  function validTexturePayload(t){ return !!(t&&Number.isFinite(t.width)&&Number.isFinite(t.height)&&t.width>0&&t.height>0&&t.data&&t.data.length===t.width*t.height*4); }
  // A texture's own mip levels (Texture.mipmaps, such as a KTX2 file's), which the export sends
  // when they are not the chain generateMipmap builds, are uploaded as three.js uploads
  // texture.mipmaps (WebGLTextures.js uploadTexture). WebGL 1 needs the chain down to 1x1, so
  // below the last level sent each level is the 2x2 box average of the one above (in linear
  // light when `decode` decodes sRGB bytes); three.js samples the last level there instead.
  function uploadMipmaps(t,format,decode){
    let w=t.width, h=t.height, level=0, last=null;
    for(const m of t.mipmaps){
      level++; w=Math.max(1,w>>1); h=Math.max(1,h>>1);
      if(!m||m.width!==w||m.height!==h||!m.data||m.data.length!==w*h*4) throw new Error("Texture mipmaps are invalid");
      last=new Uint8Array(m.data);
      gl.texImage2D(gl.TEXTURE_2D,level,format,w,h,0,format,gl.UNSIGNED_BYTE,last);
    }
    if(!last) return;
    let src=new Float32Array(w*h*4);
    for(let i=0;i<w*h*4;i++) src[i]=(i&3)===3||!decode?last[i]/255:decode(last[i]/255);
    while(w>1||h>1){
      const nw=Math.max(1,w>>1), nh=Math.max(1,h>>1), sx=w>1?2:1, sy=h>1?2:1, dst=new Float32Array(nw*nh*4), bytes=new Uint8Array(nw*nh*4);
      for(let y=0;y<nh;y++) for(let x=0;x<nw;x++) for(let c=0;c<4;c++){ let sum=0; for(let dy=0;dy<sy;dy++) for(let dx=0;dx<sx;dx++) sum+=src[4*((sy*y+dy)*w+sx*x+dx)+c]; const v=sum/(sx*sy), k=4*(y*nw+x)+c; dst[k]=v; bytes[k]=Math.round(255*Math.min(1,Math.max(0,c===3||!decode?v:linearToSrgb(v)))); }
      level++; gl.texImage2D(gl.TEXTURE_2D,level,format,nw,nh,0,format,gl.UNSIGNED_BYTE,bytes); src=dst; w=nw; h=nh;
    }
  }
  function uploadTextureData(t,tex){
    if(!validTexturePayload(t)) throw new Error("Texture payload is invalid");
    gl.bindTexture(gl.TEXTURE_2D,tex);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,t.width,t.height,0,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(t.data));
    const pot=isPow2(t.width)&&isPow2(t.height);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,pot?wrapMode(t.wrapS):gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,pot?wrapMode(t.wrapT):gl.CLAMP_TO_EDGE);
    const minFilter=t.minFilter||t.filter, magFilter=t.magFilter||t.filter;
    if(pot&&usesMipmaps(minFilter)){ if(t.mipmaps) uploadMipmaps(t,gl.RGBA,null); else gl.generateMipmap(gl.TEXTURE_2D); }
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,minFilterMode(minFilter,pot));
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,magFilterMode(magFilter));
    applyAnisotropy(gl.TEXTURE_2D,t);
    t.needsUpdate=false;
  }
  function makeTexture(t){
    if(!t) return null;
    if(t.__webglTexture) return t.__webglTexture;
    const tex=gl.createTexture();
    uploadTextureData(t,tex);
    t.__webglTexture=tex;
    return tex;
  }
  const cubeTargets=[gl.TEXTURE_CUBE_MAP_POSITIVE_X,gl.TEXTURE_CUBE_MAP_NEGATIVE_X,gl.TEXTURE_CUBE_MAP_POSITIVE_Y,gl.TEXTURE_CUBE_MAP_NEGATIVE_Y,gl.TEXTURE_CUBE_MAP_POSITIVE_Z,gl.TEXTURE_CUBE_MAP_NEGATIVE_Z];
  function makeSolidCubeTexture(){
    const tex=gl.createTexture(), data=new Uint8Array([0,0,0,255]); gl.bindTexture(gl.TEXTURE_CUBE_MAP,tex);
    for(const target of cubeTargets) gl.texImage2D(target,0,gl.RGBA,1,1,0,gl.RGBA,gl.UNSIGNED_BYTE,data);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_MIN_FILTER,gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_MAG_FILTER,gl.NEAREST);
    return {texture:tex,maxLod:0};
  }
  function makeCubeTexture(env){
    if(!env||!env.faces||env.faces.length!==6) return null;
    if(env.__webglCubeTexture) return env.__webglCubeTexture;
    const first=env.faces[0];
    if(!first||first.width!==first.height) return null;
    const tex=gl.createTexture(); gl.bindTexture(gl.TEXTURE_CUBE_MAP,tex);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    for(let i=0;i<6;i++){
      const f=env.faces[i];
      if(!f||f.width!==first.width||f.height!==first.height||f.width!==f.height||!f.data||f.data.length!==f.width*f.height*4){ gl.deleteTexture(tex); return null; }
      gl.texImage2D(cubeTargets[i],0,gl.RGBA,f.width,f.height,0,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(f.data));
    }
    const pot=isPow2(first.width)&&isPow2(first.height);
    let uploadedMipmaps=false, mipCount=0;
    // WebGL 1 permits NPOT cube faces only at level zero, without mip sampling.
    if(pot&&env.faces.every(f=>Array.isArray(f.mipmaps))){
      const count=env.faces[0].mipmaps.length;
      let complete=count>0;
      for(let level=1;complete&&level<=count;level++){
        const w=Math.max(1, first.width>>level), h=Math.max(1, first.height>>level);
        for(let i=0;i<6;i++){
          const m=env.faces[i].mipmaps[level-1];
          if(!m||m.width!==w||m.height!==h||!m.data||m.data.length!==w*h*4){ complete=false; break; }
        }
      }
      if(complete){
        mipCount=count;
        // A supplied prefix still needs a complete WebGL 1 storage pyramid.
        // Generate missing levels first so authored pixels survive the uploads.
        if(mipCount<Math.floor(Math.log2(first.width))) gl.generateMipmap(gl.TEXTURE_CUBE_MAP);
        for(let level=1;level<=mipCount;level++){
          for(let i=0;i<6;i++){
            const m=env.faces[i].mipmaps[level-1];
            gl.texImage2D(cubeTargets[i],level,gl.RGBA,m.width,m.height,0,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(m.data));
          }
        }
        uploadedMipmaps=true;
      }
    }
    const minFilter=first.minFilter||first.filter, magFilter=first.magFilter||first.filter;
    if(pot&&!uploadedMipmaps) gl.generateMipmap(gl.TEXTURE_CUBE_MAP);
    const maxLod=uploadedMipmaps?mipCount:(pot?Math.floor(Math.log2(first.width)):0);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_MIN_FILTER,minFilterMode(minFilter,pot));
    gl.texParameteri(gl.TEXTURE_CUBE_MAP,gl.TEXTURE_MAG_FILTER,magFilterMode(magFilter));
    applyAnisotropy(gl.TEXTURE_CUBE_MAP,first);
    env.__webglCubeTexture={texture:tex,maxLod:maxLod};
    return env.__webglCubeTexture;
  }
  let defaultEnvCubeTex=null;
  // The exported depth byte, stored as the depth programs' packDepthToRGBA would write it (each
  // channel an 8-bit UNORM), so static and browser-rendered maps share unpackRGBAToDepth.
  const fract=x=>x-Math.floor(x), packByte=x=>Math.round(Math.min(Math.max(x*256/255,0),1)*255);
  function packDepthBytes(v,out,o){ if(v>=1){ out[o]=out[o+1]=out[o+2]=out[o+3]=255; return; } const x=fract(v*16777216), y=fract(v*65536), z=fract(v*256); out[o]=packByte(x); out[o+1]=packByte(y-x/256); out[o+2]=packByte(z-y/256); out[o+3]=packByte(v-z/256); }
  function makeShadowTexture(s){
    if(!s) return null;
    const rgba=new Uint8Array(s.size*s.size*4);
    for(let i=0;i<s.data.length;i++) packDepthBytes(s.data[i]/255,rgba,4*i);
    const tex=gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D,tex);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
    gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,s.size,s.size,0,gl.RGBA,gl.UNSIGNED_BYTE,rgba);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST);
    return tex;
  }
  function makeDynamicShadowTarget(size,height=size){
    const tex=gl.createTexture(); gl.bindTexture(gl.TEXTURE_2D,tex);
    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL,false);
    gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,size,height,0,gl.RGBA,gl.UNSIGNED_BYTE,null);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST);
    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST);
    const fb=gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER,fb);
    gl.framebufferTexture2D(gl.FRAMEBUFFER,gl.COLOR_ATTACHMENT0,gl.TEXTURE_2D,tex,0);
    const depth=gl.createRenderbuffer(); gl.bindRenderbuffer(gl.RENDERBUFFER,depth);
    gl.renderbufferStorage(gl.RENDERBUFFER,gl.DEPTH_COMPONENT16,size,height);
    gl.framebufferRenderbuffer(gl.FRAMEBUFFER,gl.DEPTH_ATTACHMENT,gl.RENDERBUFFER,depth);
    const status=gl.checkFramebufferStatus(gl.FRAMEBUFFER);
    gl.bindFramebuffer(gl.FRAMEBUFFER,null); gl.bindRenderbuffer(gl.RENDERBUFFER,null);
    // The texture stays bound on whatever unit was active; drawing with it while
    // it is this framebuffer's colour attachment would form a feedback loop.
    gl.bindTexture(gl.TEXTURE_2D,null);
    if(activeTextureUnit>=0) boundTextures[2*activeTextureUnit]=null;
    if(status!==gl.FRAMEBUFFER_COMPLETE) throw new Error("Dynamic shadow framebuffer is incomplete");
    return {texture:tex,framebuffer:fb,depth:depth,size:size,width:size,height:height};
  }
  function packedTexture(items, channels){
    const base=items.find(t=>t);
    if(!base) return null;
    const out=Object.assign({},base,{data:new Array(4*base.width*base.height).fill(255)});
    // Repacked channels need their own storage even if the source was uploaded.
    delete out.__webglTexture; delete out.mipmaps;
    packLevel(out,items.map(t=>t&&{width:t.width,height:t.height,data:t.data}),channels);
    // When a source has its own mip levels (Texture.mipmaps), every level is packed the same way
    // from each source's level of that depth: its own level, or the 2x2 average of the level
    // above for a source without one, so each channel samples the levels its texture has.
    if(items.some(t=>t&&t.mipmaps)){
      const chains=items.map(t=>t&&[{width:t.width,height:t.height,data:t.data}].concat(ownMipChain(t)));
      out.mipmaps=[];
      for(let level=1,w=out.width,h=out.height;w>1||h>1;level++){
        w=Math.max(1,w>>1); h=Math.max(1,h>>1);
        const m={width:w,height:h,data:new Array(4*w*h).fill(255)};
        packLevel(m,chains.map(c=>c&&c[Math.min(level,c.length-1)]),channels);
        out.mipmaps.push(m);
      }
    }
    return out;
  }
  function packLevel(out,items,channels){
    for(let y=0;y<out.height;y++) for(let x=0;x<out.width;x++){
      const dst=4*(y*out.width+x);
      for(let k=0;k<4;k++){
        const src=items[k];
        if(!src) continue;
        const sx=Math.min(src.width-1,Math.floor(x*src.width/out.width));
        const sy=Math.min(src.height-1,Math.floor(y*src.height/out.height));
        out.data[dst+k]=src.data[4*(sy*src.width+sx)+channels[k]];
      }
    }
  }
  // A texture's levels below the base down to 1x1: its own levels, then 2x2 averages.
  function ownMipChain(t){
    const own=t.mipmaps||[], chain=[];
    let w=t.width, h=t.height, prev=t.data;
    while(w>1||h>1){
      const nw=Math.max(1,w>>1), nh=Math.max(1,h>>1);
      let m=own[chain.length];
      if(!m){
        const sx=w>1?2:1, sy=h>1?2:1, data=new Array(4*nw*nh);
        for(let y=0;y<nh;y++) for(let x=0;x<nw;x++) for(let c=0;c<4;c++){ let sum=0; for(let dy=0;dy<sy;dy++) for(let dx=0;dx<sx;dx++) sum+=prev[4*((sy*y+dy)*w+sx*x+dx)+c]; data[4*(y*nw+x)+c]=Math.round(sum/(sx*sy)); }
        m={width:nw,height:nh,data:data};
      }
      chain.push(m); prev=m.data; w=nw; h=nh;
    }
    return chain;
  }
  function transformPoint(m,p){ const x=p[0],y=p[1],z=p[2]; return [m[0]*x+m[4]*y+m[8]*z+m[12], m[1]*x+m[5]*y+m[9]*z+m[13], m[2]*x+m[6]*y+m[10]*z+m[14]]; }
  function transformDir(m,p){ const x=p[0],y=p[1],z=p[2]; return [m[0]*x+m[4]*y+m[8]*z, m[1]*x+m[5]*y+m[9]*z, m[2]*x+m[6]*y+m[10]*z]; }
  function boneTextureSize(count){ let size=Math.sqrt(Math.max(1,count)*4); size=Math.ceil(size/4)*4; return Math.max(size,4); }
  function writeBoneTextureData(o,size,out){ out=out||new Float32Array(size*size*4); out.fill(0); if(!(o.skin&&o.skin.bones)) return out; for(let i=0;i<o.skin.bones.length;i++){ M4.mulInto(out,i*16,o.skin.bones[i].matrix,o.skin.bindInverses[i]); } return out; }
  function makeBoneTexture(o){ const size=boneTextureSize(o.skin.bones.length), data=writeBoneTextureData(o,size); const tex=gl.createTexture(); gl.activeTexture(gl.TEXTURE13); gl.bindTexture(gl.TEXTURE_2D,tex); gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL,false); gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,size,size,0,gl.RGBA,gl.FLOAT,data); gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST); gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST); return {texture:tex,size:size,data:data}; }
  // Bones move only in applyAnimations, once per frame, so the texture is written once per frame.
  function updateBoneTexture(o){ const bt=o.boneTex; if(!bt||bt.frame===frameSerial) return; bt.frame=frameSerial; writeBoneTextureData(o,bt.size,bt.data); bindTextureUnit(boneTextureUnit,gl.TEXTURE_2D,bt.texture); selectTextureUnit(boneTextureUnit); gl.texSubImage2D(gl.TEXTURE_2D,0,0,0,bt.size,bt.size,gl.RGBA,gl.FLOAT,bt.data); }
  function skinWorldPrefix(o){ return o.bindMode==="attached"?IDENTITY4:M4.mul(o.transformMatrix||o.matrix,o.bindMatrixInverse||M4.ident()); }
  function eulerToQuat(e,order="XYZ"){ const x=e[0],y=e[1],z=e[2], c1=Math.cos(x/2), c2=Math.cos(y/2), c3=Math.cos(z/2), s1=Math.sin(x/2), s2=Math.sin(y/2), s3=Math.sin(z/2); if(order==="YXZ") return [s1*c2*c3+c1*s2*s3,c1*s2*c3-s1*c2*s3,c1*c2*s3-s1*s2*c3,c1*c2*c3+s1*s2*s3]; if(order==="ZXY") return [s1*c2*c3-c1*s2*s3,c1*s2*c3+s1*c2*s3,c1*c2*s3+s1*s2*c3,c1*c2*c3-s1*s2*s3]; if(order==="ZYX") return [s1*c2*c3-c1*s2*s3,c1*s2*c3+s1*c2*s3,c1*c2*s3-s1*s2*c3,c1*c2*c3+s1*s2*s3]; if(order==="YZX") return [s1*c2*c3+c1*s2*s3,c1*s2*c3+s1*c2*s3,c1*c2*s3-s1*s2*c3,c1*c2*c3-s1*s2*s3]; if(order==="XZY") return [s1*c2*c3-c1*s2*s3,c1*s2*c3-s1*c2*s3,c1*c2*s3+s1*s2*c3,c1*c2*c3+s1*s2*s3]; return [s1*c2*c3+c1*s2*s3,c1*s2*c3-s1*c2*s3,c1*c2*s3+s1*s2*c3,c1*c2*c3-s1*s2*s3]; }
  function buildNode(n){ n.parentMatrix=(n.parentMatrix||M4.ident()).slice(); n.baseParentMatrix=n.parentMatrix.slice(); n.basePosition=(n.basePosition||[0,0,0]).slice(); n.baseEuler=(n.baseEuler||[0,0,0]).slice(); n.baseEulerOrder=n.baseEulerOrder||"XYZ"; n.baseScale=(n.baseScale||[1,1,1]).slice(); n.baseQuaternion=(n.baseQuaternion||eulerToQuat(n.baseEuler,n.baseEulerOrder)).slice(); n.baseMatrix=n.matrix.slice(); n.animPos=n.basePosition.slice(); n.animEuler=n.baseEuler.slice(); n.animScale=n.baseScale.slice(); n.animQuat=n.baseQuaternion.slice(); n.visibilityStates=n.visibilityStates||[]; for(const state of n.visibilityStates) state.baseVisible=state.visible!==false; return n; }
  function buildCamera(cam){
    if(!cam) return null;
    if(cam.type==="array"){
      cam.cameras=(cam.cameras||[]).map(buildCamera).filter(c=>c);
      cam.viewports=(cam.viewports||[]).map(v=>[Number(v[0])||0,Number(v[1])||0,Number(v[2])||0,Number(v[3])||0]);
      return cam;
    }
    cam.localTarget=(cam.localTarget||cam.target||[0,0,0]).slice();
    cam.localUp=(cam.localUp||cam.up||[0,1,0]).slice();
    cam.baseCamera={position:(cam.position||[0,0,0]).slice(),target:(cam.target||[0,0,0]).slice(),up:(cam.up||[0,1,0]).slice(),localTarget:cam.localTarget.slice(),localUp:cam.localUp.slice(),fov:cam.fov,aspect:cam.aspect,near:cam.near,far:cam.far,zoom:cam.zoom,left:cam.left,right:cam.right,bottom:cam.bottom,top:cam.top};
    return cam;
  }
  function eachCamera(cam,fn){ if(!cam) return; if(cam.type==="array"){ for(const child of cam.cameras||[]) eachCamera(child,fn); } else fn(cam); }
  function primaryCamera(cam){ if(!cam) return null; return cam.type==="array" ? ((cam.cameras||[])[0]||null) : cam; }
  const textureAnimBindings=[["clearcoat_normal_map_","clearcoatNormalTexture"],["clearcoat_roughness_map_","clearcoatRoughnessTexture"],["iridescence_thickness_map_","iridescenceThicknessTexture"],["specular_intensity_map_","specularIntensityTexture"],["specular_color_map_","specularColorTexture"],["specular_map_","specularColorTexture"],["glossiness_map_","specularColorTexture"],["sheen_roughness_map_","sheenRoughnessTexture"],["sheen_color_map_","sheenColorTexture"],["transmission_map_","transmissionTexture"],["thickness_map_","thicknessTexture"],["iridescence_map_","iridescenceTexture"],["anisotropy_map_","anisotropyTexture"],["emissive_map_","emissiveTexture"],["roughness_map_","roughnessTexture"],["metalness_map_","metalnessTexture"],["gradient_map_","gradientTexture"],["normal_map_","normalTexture"],["alpha_map_","alphaTexture"],["light_map_","lightTexture"],["ao_map_","aoTexture"],["clearcoat_map_","clearcoatTexture"],["matcap_","matcapTexture"],["map_","texture"]];
  const textureFields=["texture","alphaTexture","emissiveTexture","aoTexture","lightTexture","roughnessTexture","metalnessTexture","normalTexture","matcapTexture","gradientTexture","clearcoatTexture","clearcoatRoughnessTexture","clearcoatNormalTexture","transmissionTexture","thicknessTexture","sheenColorTexture","sheenRoughnessTexture","iridescenceTexture","iridescenceThicknessTexture","specularIntensityTexture","specularColorTexture","anisotropyTexture"];
  function resolveTextureRefs(c){ const table=new Map(); for(const e of (c.textures||[])) if(e&&e.id!=null) table.set(e.id,e.texture||null); for(const o of (c.objects||[])) for(const f of textureFields){ const t=o[f]; if(t&&t.ref!=null) o[f]=table.get(t.ref)||null; } }
  function resolveEnvTextureRefs(c){ const table=new Map(); for(const e of (c.envTextures||[])) if(e&&e.id!=null) table.set(e.id,e.texture||null); for(const o of (c.objects||[])){ const t=o.envTexture; if(t&&t.ref!=null) o.envTexture=table.get(t.ref)||null; } }
  function objectTextures(o){ return textureFields.map(f=>o[f]).filter(t=>t); }
  let textureUpdateVersion=0;
  function textureVersion(t){ return (t&&t.__textureUpdateVersion)||0; }
  function refreshTexture(t){
    if(!t||t.needsUpdate!==true) return;
    if(t.__webglTexture) uploadTextureData(t,t.__webglTexture);
    // Every derived map must observe this change, including objects drawn later.
    t.__textureUpdateVersion=++textureUpdateVersion;
    t.needsUpdate=false;
  }
  // An object's texture list is fixed once its references resolve, so one without textures has
  // nothing to refresh. A refresh that uploads anything invalidates the object's material record.
  function refreshObjectTextures(o){
    const list=o.textureList||objectTextures(o);
    if(!list.length) return;
    const version=textureUpdateVersion, scalarTex=o.physicalScalarTex, scalar2Tex=o.physicalScalar2Tex;
    try{ refreshObjectTextureData(o,list); } finally { if(version!==textureUpdateVersion||scalarTex!==o.physicalScalarTex||scalar2Tex!==o.physicalScalar2Tex) o.materialStamp=(o.materialStamp||0)+1; }
  }
  function refreshObjectTextureData(o,list){
    for(const t of list) refreshTexture(t);
    if(physicalTexturesEnabled){
      const scalarVersion=Math.max(textureVersion(o.clearcoatTexture),textureVersion(o.clearcoatRoughnessTexture),textureVersion(o.transmissionTexture),textureVersion(o.sheenRoughnessTexture));
      if(scalarVersion>(o.physicalScalarVersion||0)){
        const packed=packedTexture([o.clearcoatTexture,o.clearcoatRoughnessTexture,o.transmissionTexture,o.sheenRoughnessTexture],[0,1,0,3]);
        if(packed){ if(o.physicalScalarTex) uploadTextureData(packed,o.physicalScalarTex); else o.physicalScalarTex=makeTexture(packed); }
        o.physicalScalarVersion=scalarVersion;
      }
      const scalar2Version=Math.max(textureVersion(o.iridescenceTexture),textureVersion(o.iridescenceThicknessTexture),textureVersion(o.specularIntensityTexture),textureVersion(o.thicknessTexture||o.anisotropyTexture));
      if(scalar2Version>(o.physicalScalar2Version||0)){
        const packed=packedTexture([o.iridescenceTexture,o.iridescenceThicknessTexture,o.specularIntensityTexture,o.thicknessTexture||o.anisotropyTexture],[0,1,3,o.thicknessTexture?1:2]);
        if(packed){ if(o.physicalScalar2Tex) uploadTextureData(packed,o.physicalScalar2Tex); else o.physicalScalar2Tex=makeTexture(packed); }
        o.physicalScalar2Version=scalar2Version;
      }
    }
  }
  function captureTextureBase(t){ if(!t||t.baseTexture) return; t.baseTexture={offset:(t.offset||[0,0]).slice(),repeat:(t.repeat||[1,1]).slice(),rotation:t.rotation||0,center:(t.center||[0,0]).slice(),matrix:(t.matrix||[1,0,0,0,1,0,0,0,1]).slice(),matrixAutoUpdate:t.matrixAutoUpdate!==false}; }
  function updateTextureMatrix(t){ if(!t||t.matrixAutoUpdate===false) return; const sx=(t.repeat||[1,1])[0], sy=(t.repeat||[1,1])[1], tx=(t.offset||[0,0])[0], ty=(t.offset||[0,0])[1], cx=(t.center||[0,0])[0], cy=(t.center||[0,0])[1], c=Math.cos(t.rotation||0), s=Math.sin(t.rotation||0); t.matrix=[sx*c,sx*s,-sx*(c*cx+s*cy)+cx+tx,-sy*s,sy*c,sy*(s*cx-c*cy)+cy+ty,0,0,1]; }
  function resetTextureAnim(t){ const b=t&&t.baseTexture; if(!b) return; t.offset=b.offset.slice(); t.repeat=b.repeat.slice(); t.rotation=b.rotation; t.center=b.center.slice(); t.matrix=b.matrix.slice(); t.matrixAutoUpdate=b.matrixAutoUpdate; }
  function textureAnimTarget(o,prop){ for(const b of textureAnimBindings) if(prop.startsWith(b[0])) return [o[b[1]],prop.slice(b[0].length)]; return null; }
  function buildObj(o){
    o.parentMatrix=(o.parentMatrix||M4.ident()).slice(); o.baseParentMatrix=o.parentMatrix.slice(); o.instanceMatrices=Array.isArray(o.instanceMatrices)?o.instanceMatrices.map(m=>m.slice()):null; o.instanceColors=(o.instanceColors&&o.instanceColors.length)?o.instanceColors.map(c=>c.slice()):null; o.instanceSource=!!(o.instanceMatrix||o.instanceMatrices); o.instanceMatrix=o.instanceMatrix?o.instanceMatrix.slice():M4.ident(); o.bindMode=o.bindMode||"attached"; o.bindMatrix=(o.bindMatrix||M4.ident()).slice(); o.bindMatrixInverse=(o.bindMatrixInverse||M4.ident()).slice(); o.basePosition=(o.basePosition||[0,0,0]).slice(); o.baseEuler=(o.baseEuler||[0,0,0]).slice(); o.baseEulerOrder=o.baseEulerOrder||"XYZ"; o.baseScale=(o.baseScale||[1,1,1]).slice(); o.baseQuaternion=(o.baseQuaternion||eulerToQuat(o.baseEuler,o.baseEulerOrder)).slice(); o.baseMatrix=o.matrix.slice(); o.transparent=o.transparent===true; o.animPos=o.basePosition.slice(); o.animEuler=o.baseEuler.slice(); o.animScale=o.baseScale.slice(); o.animQuat=o.baseQuaternion.slice();
    o.baseRenderable={visible:o.visible,color:o.color.slice(),opacity:o.opacity,transparent:o.transparent,alphaTest:o.alphaTest,depthTest:o.depthTest,depthWrite:o.depthWrite,normalScale:o.normalScale,depthNear:o.depthNear,depthFar:o.depthFar,toonSteps:o.toonSteps,roughness:o.roughness,metalness:o.metalness,clearcoat:o.clearcoat,clearcoatRoughness:o.clearcoatRoughness,clearcoatNormalScale:o.clearcoatNormalScale,transmission:o.transmission,thickness:o.thickness,attenuationDistance:o.attenuationDistance,attenuationColor:(o.attenuationColor||[1,1,1]).slice(),ior:o.ior,sheen:o.sheen,sheenColor:(o.sheenColor||[1,1,1]).slice(),sheenRoughness:o.sheenRoughness,iridescence:o.iridescence,iridescenceIor:o.iridescenceIor,iridescenceThickness:o.iridescenceThickness,iridescenceThicknessMinimum:o.iridescenceThicknessMinimum,specularIntensity:o.specularIntensity,specularColor:(o.specularColor||[1,1,1]).slice(),anisotropy:o.anisotropy,anisotropyRotation:o.anisotropyRotation,dispersion:o.dispersion,shininess:o.shininess,glossiness:o.glossiness,emissive:(o.emissive||[0,0,0]).slice(),emissiveIntensity:o.emissiveIntensity,aoIntensity:o.aoIntensity,lightMapIntensity:o.lightMapIntensity,envMapIntensity:o.envMapIntensity,pointSize:o.pointSize,pointSizeAttenuation:o.pointSizeAttenuation,linewidth:o.linewidth,lineDashed:o.lineDashed,dashSize:o.dashSize,gapSize:o.gapSize,dashScale:o.dashScale,spriteRotation:o.spriteRotation,spriteSizeAttenuation:o.spriteSizeAttenuation};
    o.visibilityStates=(o.visibilityStates&&o.visibilityStates.length)?o.visibilityStates:[{id:o.id,visible:o.visible!==false}]; for(const s of o.visibilityStates) s.baseVisible=s.visible!==false;
    o.basePositions=(o.basePositions&&o.basePositions.length)?o.basePositions.slice():o.positions.slice(); o.baseNormals=(o.normals&&o.normals.length)?o.normals.slice():new Array(o.positions.length).fill(0); o.baseTangents=(o.tangents&&o.tangents.length)?o.tangents.slice():[]; o.hasTangents=!!o.hasTangents; o.baseMorphNormals=(o.morphNormals&&o.morphNormals.length)?o.morphNormals.map(m=>m?m.slice():null):[]; o.baseMorphTangents=(o.morphTangents&&o.morphTangents.length)?o.morphTangents.map(m=>m?m.slice():null):[]; o.baseMorphWeights=(o.morphWeights||[]).slice(); o.morphWeights=o.baseMorphWeights.slice(); o.hasMorphTargets=!!((o.morphTargets&&o.morphTargets.length)||(o.baseMorphNormals&&o.baseMorphNormals.length)||(o.baseMorphTangents&&o.baseMorphTangents.length)); o.morphedPositions=null; o.morphedNormals=null; o.morphedTangents=null; o.morphDirty=o.hasMorphTargets;
    o.shaderSkin=!!(o.skin&&o.skin.bones&&o.skin.bones.length&&o.skin.bones.length<=MAX_BONES&&!o.hasMorphTargets);
    o.textureSkin=!!(o.skin&&o.skin.bones&&o.skin.bones.length>MAX_BONES&&boneTexturesEnabled&&!o.hasMorphTargets);
    o.skinDirty=!!(o.skin&&o.skin.bones&&o.skin.bones.length&&!(o.shaderSkin||o.textureSkin)); if(o.skin){ for(const b of o.skin.bones){ b.parentMatrix=(b.parentMatrix||M4.ident()).slice(); b.basePosition=(b.basePosition||[0,0,0]).slice(); b.baseEuler=(b.baseEuler||[0,0,0]).slice(); b.baseEulerOrder=b.baseEulerOrder||"XYZ"; b.baseScale=(b.baseScale||[1,1,1]).slice(); b.baseQuaternion=(b.baseQuaternion||eulerToQuat(b.baseEuler,b.baseEulerOrder)).slice(); b.baseMatrix=b.matrix.slice(); b.matrix=b.baseMatrix.slice(); b.animPos=b.basePosition.slice(); b.animEuler=b.baseEuler.slice(); b.animScale=b.baseScale.slice(); b.animQuat=b.baseQuaternion.slice(); } }
    o.hasVertexColors=!!(o.colors&&o.colors.length); const vertexCount=o.positions.length/3, defaultColors=new Array(vertexCount*3).fill(1), defaultTangents=new Array(vertexCount*4).fill(0); for(let i=0;i<vertexCount;i++){ defaultTangents[4*i]=1; defaultTangents[4*i+3]=1; }
    o.colors=(o.colors&&o.colors.length)?o.colors:defaultColors; o.tangents=(o.tangents&&o.tangents.length)?o.tangents:defaultTangents;
    o.textureList=objectTextures(o); for(const t of o.textureList) captureTextureBase(t);
    const maxIndex=o.indices.reduce((m,v)=>Math.max(m,v),0);
    o.indexType=maxIndex>65535 ? gl.UNSIGNED_INT : gl.UNSIGNED_SHORT;
    o.instanceCount=o.instanceMatrices?o.instanceMatrices.length:1;
    o.drawStart=Math.max(0,Math.min(Math.floor(Number(o.drawStart)||0),o.indices.length)); const remaining=Math.max(0,o.indices.length-o.drawStart), requested=o.drawCount==null?remaining:Math.max(0,Math.floor(Number(o.drawCount)||0)); o.count=Math.min(requested,remaining);
    o.sortCenter=o.mode==="sprite"?[0,0,0]:(o.instanceMatrices&&o.instanceMatrices.length?instancedSphere(geometrySphere(o),o.instanceMatrices).center:geometrySphere(o).center); return o;
  }
  // BufferGeometry.computeBoundingSphere (:718-800): the centre is the centre of the position box
  // grown by each relative morph target's box, and the radius reaches every displaced vertex.
  // The box grows in three.js's order (:749-756): the max corner is offset from the box the min
  // corner already expanded.
  function geometrySphere(o){
    const p=o.basePositions, n=Math.floor(p.length/3), min=[Infinity,Infinity,Infinity], max=[-Infinity,-Infinity,-Infinity], expand=(x,y,z)=>{ min[0]=Math.min(min[0],x); min[1]=Math.min(min[1],y); min[2]=Math.min(min[2],z); max[0]=Math.max(max[0],x); max[1]=Math.max(max[1],y); max[2]=Math.max(max[2],z); };
    for(let i=0;i<n;i++) expand(p[3*i],p[3*i+1],p[3*i+2]);
    if(n===0) return {center:[0,0,0],radius:0};
    const targets=(o.morphTargets||[]).filter(d=>d&&d.length>=3);
    for(const d of targets){ const dmin=[Infinity,Infinity,Infinity], dmax=[-Infinity,-Infinity,-Infinity]; for(let i=0;i+2<d.length;i+=3) for(let k=0;k<3;k++){ dmin[k]=Math.min(dmin[k],d[i+k]); dmax[k]=Math.max(dmax[k],d[i+k]); } expand(min[0]+dmin[0],min[1]+dmin[1],min[2]+dmin[2]); expand(max[0]+dmax[0],max[1]+dmax[1],max[2]+dmax[2]); }
    const center=[(min[0]+max[0])*.5,(min[1]+max[1])*.5,(min[2]+max[2])*.5];
    let radiusSq=0;
    for(let i=0;i<n;i++){ radiusSq=Math.max(radiusSq,(p[3*i]-center[0])**2+(p[3*i+1]-center[1])**2+(p[3*i+2]-center[2])**2); for(const d of targets) if(3*i+2<d.length) radiusSq=Math.max(radiusSq,(p[3*i]+d[3*i]-center[0])**2+(p[3*i+1]+d[3*i+1]-center[1])**2+(p[3*i+2]+d[3*i+2]-center[2])**2); }
    return {center:center,radius:Math.sqrt(radiusSq)};
  }
  // InstancedMesh.computeBoundingSphere (:151-180) with Sphere.applyMatrix4, union and
  // expandByPoint (Sphere.js:293-365).
  function instancedSphere(sphere,matrices){
    let center=[0,0,0], radius=-1;
    const expandByPoint=q=>{ if(radius<0){ center=q.slice(); radius=0; return; } const v=sub(q,center), lengthSq=dot(v,v); if(lengthSq>radius*radius){ const length=Math.sqrt(lengthSq), delta=(length-radius)*.5; center=add(center,scale(v,delta/length)); radius+=delta; } };
    for(const m of matrices){
      const c=transformPoint(m,sphere.center), r=sphere.radius*Math.sqrt(Math.max(m[0]*m[0]+m[1]*m[1]+m[2]*m[2],m[4]*m[4]+m[5]*m[5]+m[6]*m[6],m[8]*m[8]+m[9]*m[9]+m[10]*m[10]));
      if(r<0) continue;
      if(radius<0){ center=c; radius=r; continue; }
      if(c[0]===center[0]&&c[1]===center[1]&&c[2]===center[2]){ radius=Math.max(radius,r); continue; }
      const d=sub(c,center), l=Math.hypot(d[0],d[1],d[2]), v=l>0?scale(d,r/l):[0,0,0];
      expandByPoint(add(c,v)); expandByPoint(sub(c,v));
    }
    return {center:center,radius:radius};
  }
  for(const c of DATA.cases) c.camera=buildCamera(c.camera);
  for(const c of DATA.cases) c.nodes=(c.nodes||[]).map(buildNode);
  for(const c of DATA.cases) resolveTextureRefs(c);
  for(const c of DATA.cases) resolveEnvTextureRefs(c);
  for(const c of DATA.cases) c.objects=c.objects.map(buildObj);
  const shadowTextureSlots=shadowTextureUnits.filter(u=>maxTextureUnits>u&&maxCombinedTextureUnits>u);
  const shadowTexturesEnabled=shadowTextureSlots.length>0;
  function cloneAnimValue(v){ return Array.isArray(v)?v.slice():v; }
  function captureLightBase(l){ const b={visible:l.visible!==false,color:(l.color||[1,1,1]).slice(),groundColor:(l.groundColor||[0,0,0]).slice(),intensity:l.intensity||0,distance:l.distance||0,decay:l.decay==null?2:l.decay}; for(const k of ["position","target","direction","angle","penumbra","coneCos","penumbraCos","forward","u","v","width","height","coeffs"]) if(l[k]!==undefined) b[k]=cloneAnimValue(l[k]); return b; }
  function refreshLightDerived(l){ if(l.type==="directional"&&l.position&&l.target) l.direction=norm(sub(l.position,l.target)); else if(l.type==="spot"){ if(l.position&&l.target) l.direction=norm(sub(l.target,l.position)); const fallback=l.coneCos==null?Math.cos(Math.PI/3):Math.max(-1,Math.min(1,l.coneCos)); const angle=Math.max(0,Math.min(Math.PI,l.angle==null?Math.acos(fallback):l.angle)); const pen=Math.max(0,Math.min(1,l.penumbra==null?0:l.penumbra)); l.coneCos=Math.cos(angle); l.penumbraCos=Math.cos(angle*(1-pen)); } else if(l.type==="rectArea"&&l.position&&l.target){ const f=norm(sub(l.target,l.position)), ref=Math.abs(f[1])<.95?[0,1,0]:[1,0,0]; l.forward=f; l.u=norm(cross(ref,f)); l.v=cross(f,l.u); } }
  function isDynamicShadow(s){ return !!s&&(s.type==="directionalDynamic"||s.type==="spotDynamic"||s.type==="pointDynamic"); }
  function buildLight(l){ l.visibilityStates=(l.visibilityStates&&l.visibilityStates.length)?l.visibilityStates:[{id:l.id,visible:l.visible!==false}]; for(const s of l.visibilityStates) s.baseVisible=s.visible!==false; l.baseLight=captureLightBase(l); refreshLightDerived(l); return l; }
  for(const c of DATA.cases) c.lights=(c.lights||[]).map(buildLight);
  // The GPU half of an object, re-runnable after a context restore. Every buffer and texture is
  // made from the object's current CPU arrays: updateMorph and updateSkin write the deformed
  // arrays back into o.positions, o.normals and o.tangents, so a rebuild matches the last frame.
  function uploadObjectGPU(o){
    o.materialStamp=(o.materialStamp||0)+1;
    const vertexCount=o.positions.length/3, defaultSkinIndex=new Array(vertexCount*4).fill(0), defaultSkinWeight=new Array(vertexCount*4).fill(0);
    for(let i=0;i<vertexCount;i++) defaultSkinWeight[4*i]=1;
    const cpuDeformed=o.hasMorphTargets||!!(o.skin&&o.skin.bones&&o.skin.bones.length&&!(o.shaderSkin||o.textureSkin)), usage=cpuDeformed?gl.DYNAMIC_DRAW:gl.STATIC_DRAW;
    o.posBuf=buf(o.positions,gl.ARRAY_BUFFER,Float32Array,usage); o.nrmBuf=buf(o.normals,gl.ARRAY_BUFFER,Float32Array,usage); o.tanBuf=buf(o.tangents,gl.ARRAY_BUFFER,Float32Array,usage); o.uvBuf=buf(o.uvs); o.uv2Buf=buf(o.uv2s||o.uvs); o.colorBuf=buf(o.colors); o.lineDistanceBuf=buf(o.lineDistances||new Array(vertexCount).fill(0)); o.skinIndexBuf=buf(o.skin?o.skin.indices:defaultSkinIndex); o.skinWeightBuf=buf(o.skin?o.skin.weights:defaultSkinWeight);
    o.tex=makeTexture(o.texture); o.alphaTex=makeTexture(o.alphaTexture); o.emissiveTex=makeTexture(o.emissiveTexture); o.aoTex=makeTexture(o.aoTexture); o.lightTex=makeTexture(o.lightTexture); o.roughnessTex=makeTexture(o.roughnessTexture); o.metalnessTex=makeTexture(o.metalnessTexture); o.normalTex=makeTexture(o.normalTexture); o.clearcoatNormalTex=clearcoatNormalTexturesEnabled?makeTexture(o.clearcoatNormalTexture):null; o.matcapTex=makeTexture(o.matcapTexture); o.gradientTex=makeTexture(o.gradientTexture); o.physicalScalarTex=physicalTexturesEnabled?makeTexture(packedTexture([o.clearcoatTexture,o.clearcoatRoughnessTexture,o.transmissionTexture,o.sheenRoughnessTexture],[0,1,0,3])):null; o.physicalScalar2Tex=physicalTexturesEnabled?makeTexture(packedTexture([o.iridescenceTexture,o.iridescenceThicknessTexture,o.specularIntensityTexture,o.thicknessTexture||o.anisotropyTexture],[0,1,3,o.thicknessTexture?1:2])):null; o.sheenColorTex=physicalTexturesEnabled?makeTexture(o.sheenColorTexture):null; o.specularColorTex=physicalTexturesEnabled?makeTexture(o.specularColorTexture):null; o.boneTex=o.textureSkin?makeBoneTexture(o):null; o.envCubeTex=cubeTexturesEnabled?makeCubeTexture(o.envTexture):null;
    if(o.indexType===gl.UNSIGNED_INT && !gl.getExtension("OES_element_index_uint")) throw new Error("OES_element_index_uint is required for this exported geometry");
    o.idxBuf=buf(o.indices,gl.ELEMENT_ARRAY_BUFFER,o.indexType===gl.UNSIGNED_INT ? Uint32Array : Uint16Array);
    const instMats=(o.instanceMatrices&&o.instanceMatrices.length)?o.instanceMatrices:null, instColData=instMats?new Array(instMats.length*3).fill(1):null;
    if(instMats&&o.instanceColors) for(let i=0;i<instMats.length&&i<o.instanceColors.length;i++){ const c=o.instanceColors[i]; instColData[3*i]=c[0]; instColData[3*i+1]=c[1]; instColData[3*i+2]=c[2]; }
    o.instanceBuf=instMats?buf(instMats.flat()):null; o.instanceColorBuf=instMats?buf(instColData):null; o.instanceBufCount=instMats?instMats.length:0;
  }
  // A light's GPU half: a static shadow map, and a dynamic shadow target made again on first use.
  function uploadLightGPU(l){ l.dynamicShadowTarget=null; l.shadowTexture=(l.shadow&&shadowTexturesEnabled&&!isDynamicShadow(l.shadow))?makeShadowTexture(l.shadow):null; }
  // makeTexture and makeCubeTexture memoise an upload on its texture record, so a rebuild drops
  // those keys first or it hands back the lost context's handles. three.js replaces its whole
  // property map instead (WebGLProperties.js:38-42). No gl.delete* is issued for dead names.
  function resetTextureUploads(c){
    for(const e of (c.textures||[])) if(e&&e.texture) delete e.texture.__webglTexture;
    for(const e of (c.envTextures||[])) if(e&&e.texture) delete e.texture.__webglCubeTexture;
    for(const o of (c.objects||[])){ for(const t of objectTextures(o)) delete t.__webglTexture; if(o.envTexture) delete o.envTexture.__webglCubeTexture; }
  }
  // The shader sources and capability flags were built for the first context. A restored context
  // is used only if it still provides them; otherwise the rebuild says why instead of drawing
  // with a texture unit or extension it no longer has.
  function checkRestoredCapabilities(){
    const units=gl.getParameter(gl.MAX_TEXTURE_IMAGE_UNITS)||0, combined=gl.getParameter(gl.MAX_COMBINED_TEXTURE_IMAGE_UNITS)||0, vertexUnits=gl.getParameter(gl.MAX_VERTEX_TEXTURE_IMAGE_UNITS)||0;
    if(gl.isContextLost()) throw contextLostError("capability check");
    if(units<maxTextureUnits||combined<maxCombinedTextureUnits||vertexUnits<vertexTextureUnits) throw new Error("the WebGL context exposes fewer texture units ("+units+"/"+combined+"/"+vertexUnits+") than the viewer was built for ("+maxTextureUnits+"/"+maxCombinedTextureUnits+"/"+vertexTextureUnits+")");
    if(boneTexturesEnabled&&!floatTextureExt) throw new Error("the WebGL context no longer exposes OES_texture_float, which the bone-texture path requires");
    if(builtWithTextureLod&&!textureLodExt) throw new Error("the WebGL context no longer exposes EXT_shader_texture_lod, which the compiled environment shader requires");
  }
  // Every GPU resource comes from here, at start-up and after a restore: extensions, the attribute
  // tracker, programs, shared textures, and each object's and light's GPU half.
  function initGLResources(){
    derivativesExt=gl.getExtension("OES_standard_derivatives");
    warnMissingDerivatives();
    instancingExt=gl.getExtension("ANGLE_instanced_arrays");
    anisotropyExt=gl.getExtension("EXT_texture_filter_anisotropic")||gl.getExtension("MOZ_EXT_texture_filter_anisotropic")||gl.getExtension("WEBKIT_EXT_texture_filter_anisotropic");
    maxTextureAnisotropy=anisotropyExt?gl.getParameter(anisotropyExt.MAX_TEXTURE_MAX_ANISOTROPY_EXT):1;
    floatTextureExt=gl.getExtension("OES_texture_float"); textureLodExt=gl.getExtension("EXT_shader_texture_lod");
    checkRestoredCapabilities();
    initAttribTracker();
    initGLPrograms();
    defaultEnvCubeTex=cubeTexturesEnabled?makeSolidCubeTexture():null;
    for(const c of DATA.cases) resetTextureUploads(c);
    for(const c of DATA.cases){ for(const o of c.objects) uploadObjectGPU(o); for(const l of (c.lights||[])) uploadLightGPU(l); }
    if(gl.isContextLost()) throw contextLostError("resource upload");
    glRebuildCount++;
  }
  // A context lost while starting up is rebuilt once the browser restores it. As in render(), an
  // error raised while the context is lost is the loss, whatever a dead call made it throw.
  try{ initGLResources(); }catch(err){ if(!(err&&err.contextLost)&&!gl.isContextLost()) throw err; needsGLRebuild=true; }
  // Export cases may reuse the same Julia scene or mesh. A track only
  // updates the copies in its own case, including split draws and bones.
  function animationTargets(c){
    const objectById = new Map(); for(const o of c.objects) if(!objectById.has(o.id)) objectById.set(o.id,[]); for(const o of c.objects) objectById.get(o.id).push(o);
    const lightById = new Map(); for(const l of c.lights||[]){ if(!lightById.has(l.id)) lightById.set(l.id,[]); lightById.get(l.id).push(l); }
    const cameraById = new Map(); eachCamera(c.camera,cam=>{ if(cam.id==null) return; if(!cameraById.has(cam.id)) cameraById.set(cam.id,[]); cameraById.get(cam.id).push(cam); });
    const morphById = new Map(); for(const o of c.objects) for(const id of (o.morphTargetIds||[o.id])){ if(!morphById.has(id)) morphById.set(id,[]); morphById.get(id).push(o); }
    const visibilityById = new Map(); for(const o of c.objects) for(const s of (o.visibilityStates||[])){ if(!visibilityById.has(s.id)) visibilityById.set(s.id,[]); visibilityById.get(s.id).push(s); } for(const l of c.lights||[]) for(const s of (l.visibilityStates||[])){ if(!visibilityById.has(s.id)) visibilityById.set(s.id,[]); visibilityById.get(s.id).push(s); } for(const n of c.nodes||[]) for(const state of n.visibilityStates||[]){ if(!visibilityById.has(state.id)) visibilityById.set(state.id,[]); visibilityById.get(state.id).push(state); }
    const nodeById = new Map(); for(const n of c.nodes||[]){ if(!nodeById.has(n.id)) nodeById.set(n.id,[]); nodeById.get(n.id).push(n); } for(const o of c.objects) if(o.skin) for(const b of o.skin.bones){ if(!nodeById.has(b.id)) nodeById.set(b.id,[]); nodeById.get(b.id).push(b); }
    return {objectById,lightById,cameraById,morphById,visibilityById,nodeById};
  }
  for(const c of DATA.cases) c.animationTargets=animationTargets(c);
  // Constant values of disabled attribute arrays are context state per location, kept like
  // three.js keeps its attribute state (WebGLBindingStates); resetGLState forgets them.
  const genericAttribs=[];
  function genericAttrib3(loc,x,y,z){ if(loc<0) return; const g=genericAttribs[loc]; if(g&&g[0]===x&&g[1]===y&&g[2]===z) return; gl.vertexAttrib3f(loc,x,y,z); genericAttribs[loc]=[x,y,z]; }
  function attrib(p,name,b,size=3){ const loc=attributeLocation(p,name); if(loc<0)return; gl.bindBuffer(gl.ARRAY_BUFFER,b); enableAttribAt(loc,0); gl.vertexAttribPointer(loc,size,gl.FLOAT,false,0,0); }
  function drawOffset(o){ return o.drawStart*(o.indexType===gl.UNSIGNED_INT?4:2); }
  // The instanced path is chosen by what the object is, as in three.js (WebGLRenderer.js:1337):
  // only an object with its own instance matrices draws instanced. Every location is looked up
  // before anything is enabled, so a program without all four matrix columns (the sprite program
  // declares none) vetoes the GPU path with the context untouched, and the caller draws each
  // instance on the exact CPU path instead of claiming a transform it did not supply.
  const INSTANCE_MATRIX_ATTRIBUTES=["aInstanceMatrix0","aInstanceMatrix1","aInstanceMatrix2","aInstanceMatrix3"], instanceLocationScratch=[0,0,0,0];
  function instanceAttribs(p,o){
    if(!(instancingExt&&o.instanceBuf&&o.instanceCount>0&&o.instanceCount<=o.instanceBufCount)) return false;
    const names=INSTANCE_MATRIX_ATTRIBUTES, stride=64, locs=instanceLocationScratch;
    for(let i=0;i<4;i++){ const loc=attributeLocation(p,names[i]); if(loc<0) return false; locs[i]=loc; }
    const colorLoc=attributeLocation(p,"aInstanceColor");
    gl.bindBuffer(gl.ARRAY_BUFFER,o.instanceBuf);
    for(let i=0;i<4;i++){ enableAttribAt(locs[i],1); gl.vertexAttribPointer(locs[i],4,gl.FLOAT,false,stride,i*16); }
    if(colorLoc>=0){ gl.bindBuffer(gl.ARRAY_BUFFER,o.instanceColorBuf); enableAttribAt(colorLoc,1); gl.vertexAttribPointer(colorLoc,3,gl.FLOAT,false,0,0); }
    return true;
  }
  // A glTF cubic-spline rotation is copied raw only before its first key: at the first key
  // Interpolant.evaluate still interpolates and GLTFCubicSplineQuaternionInterpolant normalizes
  // (GLTFLoader.js), as Julia's _track_value does.
  function sampleTrack(tr,t,ends){ const times=tr.times; if(times.length===0) return null; const stride=tr.kind==="quat"?4:(tr.kind==="weights"?tr.stride:(tr.kind==="number"?1:3)); if(t<times[0]||(t===times[0]&&!(tr.kind==="quat"&&tr.interpolation==="cubicspline"))) return tr.values.slice(0,stride); if(t>=times[times.length-1]){ const j=times.length-1; return tr.values.slice(j*stride,j*stride+stride); } let i=0; while(i+1<times.length && times[i+1]<=t)i++; if(tr.interpolation==="step") return tr.values.slice(i*stride,i*stride+stride); const hi=Math.min(i+1,times.length-1); const a=times[i], b=times[hi]; const u=b===a?0:(t-a)/(b-a); if(tr.interpolation==="cubic" && tr.kind==="vec3") return catmull3(times,tr.values,i,t,ends); if(tr.interpolation==="cubic" && tr.kind==="number") return catmullN(times,tr.values,i,t,1,ends); const p=tr.values.slice(i*stride,i*stride+stride), q=tr.values.slice(hi*stride,hi*stride+stride); if(tr.interpolation==="cubicspline"){ const h=b-a; const m1=scaleN(tr.outTangents.slice(i*stride,i*stride+stride),h), m2=scaleN(tr.inTangents.slice(hi*stride,hi*stride+stride),h); const r=hermiteN(p,q,m1,m2,u); return tr.kind==="quat"?norm4(r):r; } return tr.kind==="quat"?slerp(p,q,u):(tr.kind==="weights"?mixN(p,q,u):(tr.kind==="number"?[mix(p[0],q[0],u)]:mix3(p,q,u))); }
  // Endings of "cubic" tracks for the loop being played, packed as catmullN reads them: Julia's
  // _animation_cubic_endings (controls.jl), after three.js AnimationAction._setEndings
  // (AnimationAction.js): zero slope for once and pingpong; for repeat, zero slope only at the
  // start of the first loop and the end of the last one, wrap around across every seam.
  function cubicEndings(clip,t){ const d=clip.duration||0, x=t*(clip.timeScale==null?1:clip.timeScale), reps=clip.repetitions==null?-1:clip.repetitions; if((clip.loop||"repeat")!=="repeat"||!(d>0)) return 4; let start, end; if(x>=0){ const k=Math.floor(x/d); start=k===0; end=reps===0||(reps>=2&&k===reps-1); } else { start=reps>=1&&Math.ceil(-x/d)-1===reps-1; end=false; } return (start?3:6)+(end?1:2); }
  // Clip time of an action played from its start in frame steps (_animation_loop_time,
  // controls.jl; three.js AnimationAction._updateTime, AnimationAction.js:724-880). A loop wraps
  // to its start, every wrap counts as a loop in either direction (the first wrap below zero is
  // free), and a finished unclamped action is disabled: null, so the clip leaves the exported
  // (original) pose in place. A clamped finish keeps the loop count from before the final wrap,
  // which sets the pingpong mirror of the held pose.
  function clipTime(clip,t){ const d=clip.duration||0, x=t*(clip.timeScale==null?1:clip.timeScale), loop=clip.loop||"repeat", reps=clip.repetitions==null?-1:clip.repetitions, clamp=!!clip.clampWhenFinished; if(x===0) return 0; if(loop==="once"){ if(x>0&&x<d) return x; if(!clamp) return null; return x>=d?d:0; } if(d<=0) return 0; let time=x, lc=x>0?0:-1; if(time>=d||time<0){ const q=Math.floor(time/d), ld=Math.max(-9007199254740992,Math.min(9007199254740992,q)); time-=d*q; lc+=Math.abs(ld); if(reps>=0&&reps-lc<=0){ if(!clamp) return null; time=x>0?d:0; const kept=(x>0?Math.max(reps,1):reps)-1; return loop==="pingpong"&&kept>=0&&kept%2===1?d-time:time; } } return loop==="pingpong"&&lc%2===1?d-time:time; }
  // Math.hypot is a variadic builtin V8 does not inline: per triple it allocated and cost three
  // times this max-scaled length, which is as overflow-safe and rounds within 4 ulps of it.
  function normalizeTriples(a,stride){ for(let b=0;b+2<a.length;b+=stride){ const x=a[b],y=a[b+1],z=a[b+2], ax=Math.abs(x), ay=Math.abs(y), az=Math.abs(z); let l; if(ax===Infinity||ay===Infinity||az===Infinity) l=Infinity; else { const s=Math.max(ax,ay,az); if(!(s>0)) continue; const u=x/s,v=y/s,w=z/s; l=Math.sqrt(u*u+v*v+w*w)*s; } if(l>1e-12){ a[b]=x/l; a[b+1]=y/l; a[b+2]=z/l; } } return a; }
  // A morphed object's CPU arrays and their Float32 upload copies are made once and rewritten in
  // place, so a frame allocates nothing for them, and a frame whose weights equal the ones last
  // applied (Object.is per entry) keeps the arrays and buffers it already holds.
  function morphScratch(o,key,length){ let a=o[key]; if(!a||a.length!==length) a=o[key]=new Float64Array(length); return a; }
  function morphUpload(o,key,values,buffer){ let a=o[key]; if(!a||a.length!==values.length) a=o[key]=new Float32Array(values.length); for(let i=0;i<values.length;i++) a[i]=values[i]; gl.bindBuffer(gl.ARRAY_BUFFER,buffer); gl.bufferSubData(gl.ARRAY_BUFFER,0,a); }
  function sameMorphWeights(a,b){ if(!a||!b||a.length!==b.length) return false; for(let i=0;i<a.length;i++) if(!Object.is(a[i],b[i])) return false; return true; }
  function updateMorph(o){ if(!(o.hasMorphTargets&&o.morphDirty)) return; o.morphDirty=false; if(o.morphedPositions&&sameMorphWeights(o.morphWeights,o.appliedMorphWeights)) return; const bp=o.basePositions, bn=o.baseNormals, bt=o.hasTangents?o.baseTangents:null, p=morphScratch(o,"morphPositionScratch",bp.length), n=morphScratch(o,"morphNormalScratch",bn.length), tan=bt?morphScratch(o,"morphTangentScratch",bt.length):null; for(let i=0;i<bp.length;i++) p[i]=bp[i]; for(let i=0;i<bn.length;i++) n[i]=bn[i]; if(tan) for(let i=0;i<bt.length;i++) tan[i]=bt[i]; const count=Math.max(o.morphTargets?o.morphTargets.length:0,o.baseMorphNormals?o.baseMorphNormals.length:0,o.baseMorphTangents?o.baseMorphTangents.length:0); for(let ti=0;ti<count;ti++){ const w=o.morphWeights[ti]||0, d=o.morphTargets?o.morphTargets[ti]:null, dn=o.baseMorphNormals?o.baseMorphNormals[ti]:null, dt=o.baseMorphTangents?o.baseMorphTangents[ti]:null; if(!w) continue; if(d) for(let i=0;i<Math.min(p.length,d.length);i++) p[i]+=d[i]*w; if(dn) for(let i=0;i<Math.min(n.length,dn.length);i++) n[i]+=dn[i]*w; if(tan&&dt) for(let vi=0;vi<tan.length/4;vi++){ tan[4*vi]+= (dt[3*vi]||0)*w; tan[4*vi+1]+= (dt[3*vi+1]||0)*w; tan[4*vi+2]+= (dt[3*vi+2]||0)*w; } } normalizeTriples(n,3); if(tan) normalizeTriples(tan,4); o.morphedPositions=p; o.morphedNormals=n; o.morphedTangents=tan; o.positions=p; o.normals=n; morphUpload(o,"morphPositionUpload",p,o.posBuf); morphUpload(o,"morphNormalUpload",n,o.nrmBuf); if(tan){ o.tangents=tan; morphUpload(o,"morphTangentUpload",tan,o.tanBuf); } const applied=o.appliedMorphWeights||(o.appliedMorphWeights=[]); applied.length=o.morphWeights.length; for(let i=0;i<applied.length;i++) applied[i]=o.morphWeights[i]; }
  // The bone palette is a Float64Array: in a plain array every product stored by mulInto was
  // boxed, about 12 KB a frame in the skin_world_animated fixture (CDP heap sampling).
  function skinMatrices(o){ const out=(o.boneMatrices||(o.boneMatrices=new Float64Array(MAX_BONES*16))).fill(0); for(let i=0;i<MAX_BONES;i++){ out[i*16]=1; out[i*16+5]=1; out[i*16+10]=1; out[i*16+15]=1; } if(o.shaderSkin){ for(let i=0;i<o.skin.bones.length;i++){ M4.mulInto(out,i*16,o.skin.bones[i].matrix,o.skin.bindInverses[i]); } } return out; }
  // CPU skinning keeps its output arrays, bone matrices and upload buffers on the object
  // (skinScratch), so an animated frame allocates nothing per vertex or per bone; they are
  // Float64Arrays, as a plain array boxes each double stored into it.
  function skinScratch(o,np,nn,nt,nb){ let sc=o.skinScratch; if(!sc||sc.p.length!==np||sc.n.length!==nn||(nt&&(!sc.tan||sc.tan.length!==nt))||sc.mats.length!==nb){ sc=o.skinScratch={p:new Float64Array(np),n:new Float64Array(nn),tan:nt?new Float64Array(nt):null,mats:Array.from({length:nb},()=>new Float64Array(16)),t1:new Float64Array(16),t2:new Float64Array(16),linear:new Float64Array(16),normal:new Float64Array(9),p32:new Float32Array(np),n32:new Float32Array(nn),tan32:nt?new Float32Array(nt):null}; } return sc; }
  function updateSkin(o){ if(!(o.skin&&o.skinDirty)) return; if(o.shaderSkin||o.textureSkin){ o.skinDirty=false; return; } const base=o.morphedPositions||o.basePositions, baseN=o.morphedNormals||o.baseNormals, baseT=o.morphedTangents||o.baseTangents, skin=o.skin, bind=o.bindMatrix||IDENTITY4, bindInv=skinWorldPrefix(o), sc=skinScratch(o,base.length,baseN.length,o.hasTangents?baseT.length:0,skin.bones.length), p=sc.p.fill(0), n=sc.n, tan=o.hasTangents?sc.tan.fill(0):null, mats=sc.mats, linear=sc.linear, normalScratch=sc.normal; for(let i=0;i<skin.bones.length;i++){ M4.mulInto(sc.t1,0,skin.bones[i].matrix,skin.bindInverses[i]); M4.mulInto(sc.t2,0,bindInv,sc.t1); M4.mulInto(mats[i],0,sc.t2,bind); } for(let vi=0;vi<base.length/3;vi++){ linear.fill(0); linear[15]=1; let weightSum=0; const vx=base[3*vi], vy=base[3*vi+1], vz=base[3*vi+2], vn0=baseN[3*vi]||0, vn1=baseN[3*vi+1]||0, vn2=baseN[3*vi+2]||0, vt0=tan?(baseT[4*vi]??1):0, vt1=tan?(baseT[4*vi+1]||0):0, vt2=tan?(baseT[4*vi+2]||0):0; if(tan) tan[4*vi+3]=baseT[4*vi+3]==null?1:baseT[4*vi+3]; for(let k=0;k<4;k++){ const w=skin.weights[4*vi+k]||0, bi=skin.indices[4*vi+k]||0; if(!w) continue; weightSum+=w; const m=mats[bi]; for(let col=0;col<3;col++) for(let row=0;row<3;row++) linear[4*col+row]+=m[4*col+row]*w; p[3*vi]+=(m[0]*vx+m[4]*vy+m[8]*vz+m[12])*w; p[3*vi+1]+=(m[1]*vx+m[5]*vy+m[9]*vz+m[13])*w; p[3*vi+2]+=(m[2]*vx+m[6]*vy+m[10]*vz+m[14])*w; if(tan){ tan[4*vi]+=(m[0]*vt0+m[4]*vt1+m[8]*vt2)*w; tan[4*vi+1]+=(m[1]*vt0+m[5]*vt1+m[9]*vt2)*w; tan[4*vi+2]+=(m[2]*vt0+m[6]*vt1+m[10]*vt2)*w; } } if(weightSum>0&&weightSum!==1){ p[3*vi]/=weightSum; p[3*vi+1]/=weightSum; p[3*vi+2]/=weightSum; } const nm=M4.normal3(linear,normalScratch), nx=nm[0]*vn0+nm[3]*vn1+nm[6]*vn2, ny=nm[1]*vn0+nm[4]*vn1+nm[7]*vn2, nz=nm[2]*vn0+nm[5]*vn1+nm[8]*vn2, nl=Math.hypot(nx,ny,nz); n[3*vi]=nl>0?nx/nl:0; n[3*vi+1]=nl>0?ny/nl:0; n[3*vi+2]=nl>0?nz/nl:0; if(tan){ tan[4*vi+3]*=M4.orientation3(linear); const tl=Math.hypot(tan[4*vi],tan[4*vi+1],tan[4*vi+2]); if(tl>1e-12){ tan[4*vi]/=tl; tan[4*vi+1]/=tl; tan[4*vi+2]/=tl; } else { tan[4*vi]=baseT[4*vi]??1; tan[4*vi+1]=baseT[4*vi+1]||0; tan[4*vi+2]=baseT[4*vi+2]||0; } } } o.positions=p; o.normals=n; sc.p32.set(p); sc.n32.set(n); gl.bindBuffer(gl.ARRAY_BUFFER,o.posBuf); gl.bufferSubData(gl.ARRAY_BUFFER,0,sc.p32); gl.bindBuffer(gl.ARRAY_BUFFER,o.nrmBuf); gl.bufferSubData(gl.ARRAY_BUFFER,0,sc.n32); if(tan){ o.tangents=tan; sc.tan32.set(tan); gl.bindBuffer(gl.ARRAY_BUFFER,o.tanBuf); gl.bufferSubData(gl.ARRAY_BUFFER,0,sc.tan32); } o.skinDirty=false; }
  function glossinessFromShininess(n){ return Math.max(0,Math.min(1,1-Math.pow(2/(Math.max(n,0.0001)+2),0.25))); }
  function shininessFromGlossiness(g){ const r=1-Math.max(0,Math.min(1,g)); return Math.max(2/Math.max(Math.pow(r,4),0.0001)-2,0.0001); }
  function assignComponent(dst,component,v){ if(component>0) dst[component-1]=v[0]; else for(let i=0;i<Math.min(dst.length,v.length);i++) dst[i]=v[i]; return dst; }
  function setTextureAnim(o,prop,v,component=0){ const hit=textureAnimTarget(o,prop); if(!hit) return false; const t=hit[0], field=hit[1]; if(!t) return false; if(field==="matrix_auto_update"){ t.matrixAutoUpdate=v[0]>=.5; updateTextureMatrix(t); return true; } if(field==="rotation"){ t.rotation=component>0?v[0]:v[0]; updateTextureMatrix(t); return true; } if(field==="offset"||field==="repeat"||field==="center"){ assignComponent(t[field],component,v); updateTextureMatrix(t); return true; } return false; }
  function setRenderableAnim(o,prop,v,component=0){ if(setTextureAnim(o,prop,v,component)) return true; if(!(prop in o)) return false; if(prop==="visible"||prop==="spriteSizeAttenuation"||typeof o[prop]==="boolean"){ o[prop]=v[0]>=.5; return true; } if(Array.isArray(o[prop])) assignComponent(o[prop],component,v); else o[prop]=component>0?v[0]:v[0]; if(prop==="shininess") o.glossiness=glossinessFromShininess(o.shininess); if(prop==="glossiness") o.shininess=shininessFromGlossiness(o.glossiness); return true; }
  function resetRenderableAnim(o){ const b=o.baseRenderable; if(!b)return; for(const k in b) o[k]=Array.isArray(b[k])?b[k].slice():b[k]; for(const t of objectTextures(o)) resetTextureAnim(t); for(const s of (o.visibilityStates||[])) s.visible=s.baseVisible; }
  // Only a track on an object's own material or texture properties, or on a texture the object
  // shares, can change what resetRenderableAnim restores; every other object keeps its base
  // material values, so it skips that reset and keeps its recorded material uniforms.
  const NON_MATERIAL_TRACKS=new Set(["position","scale","quaternion","rotation","morph_target_influences","visible"]);
  function markMaterialAnimation(c){
    const {objectById}=c.animationTargets;
    const animated=new Set(), textures=new Set();
    for(const clip of c.animations) for(const tr of clip.tracks){ if(NON_MATERIAL_TRACKS.has(tr.property)) continue; for(const o of (objectById.get(tr.target)||[])){ animated.add(o); const hit=textureAnimTarget(o,tr.property); if(hit&&hit[0]) textures.add(hit[0]); } }
    for(const o of c.objects) o.materialAnimated=animated.has(o)||o.textureList.some(t=>textures.has(t));
    c.materialAnimationMarked=true;
  }
  function setLightAnim(l,prop,v,component=0){ if(!(prop in l)) return false; if(prop==="visible"){ l.visible=v[0]>=.5; refreshLightDerived(l); return true; } if(Array.isArray(l[prop])) assignComponent(l[prop],component,v); else l[prop]=component>0?v[0]:v[0]; refreshLightDerived(l); return true; }
  function resetLightAnim(l){ const b=l.baseLight; if(!b)return; for(const k in b) l[k]=cloneAnimValue(b[k]); for(const s of (l.visibilityStates||[])) s.visible=s.baseVisible; refreshLightDerived(l); }
  function setCameraAnim(cam,prop,v,component=0){ if(!cam||!(prop in cam)) return false; if(prop==="target"||prop==="up"){ assignComponent(prop==="target"?cam.localTarget:cam.localUp,component,v); if(cam.rotationDriven&&cam.ignoreParentScale) cam.viewDriven=true; return true; } if(Array.isArray(cam[prop])) assignComponent(cam[prop],component,v); else cam[prop]=component>0?v[0]:v[0]; return true; }
  function resetCameraAnim(cam){ if(!cam)return; if(cam.type==="array"){ for(const child of cam.cameras||[]) resetCameraAnim(child); return; } cam.viewDriven=false; const b=cam.baseCamera; if(!b)return; for(const k in b) if(b[k]!==undefined) cam[k]=Array.isArray(b[k])?b[k].slice():b[k]; }
  function setNodeAnim(n,prop,v,component=0){ if(prop==="position") assignComponent(n.animPos,component,v); else if(prop==="scale") assignComponent(n.animScale,component,v); else if(prop==="quaternion"){ assignComponent(n.animQuat,component,v); n.animQuat=norm4(n.animQuat); } else if(prop==="rotation"){ assignComponent(n.animEuler,component,v); n.animQuat=eulerToQuat(n.animEuler,n.baseEulerOrder||"XYZ"); } n.matrix=M4.mul(n.parentMatrix||M4.ident(),M4.trs(n.animPos,n.animQuat,n.animScale)); }
  function updateTransformGraph(c){
    const nodeMap=new Map(), state=new Map();
    for(const n of c.nodes||[]) nodeMap.set(n.id,n);
    for(const o of c.objects) if(!nodeMap.has(o.id)) nodeMap.set(o.id,o);
    const resolve=n=>{
      const status=state.get(n.id);
      if(status===2) return n.transformMatrix;
      if(status===1) throw new Error("Cyclic exported transform hierarchy");
      state.set(n.id,1);
      const parentNode=n.parentId?nodeMap.get(n.parentId):null;
      const parent=parentNode?resolve(parentNode):(n.baseParentMatrix||M4.ident());
      n.parentMatrix=parent;
      n.transformMatrix=M4.mul(parent,M4.trs(n.animPos,n.animQuat,n.animScale));
      n.matrix=n.transformMatrix;
      state.set(n.id,2);
      return n.transformMatrix;
    };
    for(const n of nodeMap.values()) resolve(n);
    for(const o of c.objects){
      const source=nodeMap.get(o.id), world=resolve(source);
      o.parentMatrix=source.parentMatrix;
      o.transformMatrix=world;
      o.matrix=o.skin?M4.ident():M4.mul(world,o.instanceMatrix||M4.ident());
    }
    c.nodeMap=nodeMap;
  }
  function multiplyQuaternion(a,b){
    return [a[3]*b[0]+a[0]*b[3]+a[1]*b[2]-a[2]*b[1],
            a[3]*b[1]-a[0]*b[2]+a[1]*b[3]+a[2]*b[0],
            a[3]*b[2]+a[0]*b[1]-a[1]*b[0]+a[2]*b[3],
            a[3]*b[3]-a[0]*b[0]-a[1]*b[1]-a[2]*b[2]];
  }
  function rotationWithoutScale(node,graph){
    let quaternion=[0,0,0,1];
    for(let current=node;current;current=current.parentId?graph.get(current.parentId):null)
      quaternion=multiplyQuaternion(current.animQuat,quaternion);
    return M4.trs([0,0,0],norm4(quaternion),[1,1,1]);
  }
  function updateViewAndLightPoses(c){
    const graph=c.nodeMap;
    eachCamera(c.camera,cam=>{
      const node=graph.get(cam.id);
      if(!node) throw new Error("Missing camera transform node "+cam.id);
      const parent=node.parentMatrix||M4.ident();
      cam.position=transformPoint(node.transformMatrix,[0,0,0]);
      // A rotation-driven glTF camera whose target/up were animated is
      // retargeted through the ignoreParentScale look-at path, matching the
      // CPU-side setproperty! rotation sync.
      if(cam.rotationDriven && !cam.viewDriven){
        const rotation=cam.ignoreParentScale?rotationWithoutScale(node,graph):
          M4.mul(parent,M4.trs([0,0,0],node.animQuat,[1,1,1]));
        const direction=norm(transformDir(rotation,[0,0,-1]));
        cam.target=add(cam.position,direction);
        cam.up=norm(transformDir(rotation,[0,1,0]));
      }else if(cam.ignoreParentScale){
        const parentNode=node.parentId?graph.get(node.parentId):null;
        const rotation=rotationWithoutScale(parentNode,graph);
        cam.target=add(cam.position,transformDir(rotation,sub(cam.localTarget,node.animPos)));
        cam.up=norm(transformDir(rotation,cam.localUp));
      }else{
        cam.target=transformPoint(parent,cam.localTarget);
        cam.up=node.parentId?norm(transformDir(parent,cam.localUp)):cam.localUp.slice();
      }
    });
    for(const light of c.lights||[]){
      // three.js aims the sky hemisphere along the normalized world position of the light
      // (WebGLLights.js:634-635 setFromMatrixPosition(matrixWorld), transformDirection); an animated light
      // or ancestor moves it. Zero stays zero, as in Julia's _hemisphere_direction.
      if(light.type==="hemisphere"){ const node=graph.get(light.id); if(node) light.direction=norm(transformPoint(node.transformMatrix,[0,0,0])); continue; }
      if(!light.position) continue;
      const node=graph.get(light.id);
      if(!node) throw new Error("Missing light transform node "+light.id);
      light.position=transformPoint(node.transformMatrix,[0,0,0]);
      if(light.rotationDriven){
        const direction=norm(transformDir(node.transformMatrix,[0,0,-1]));
        light.target=add(light.position,direction);
        refreshLightDerived(light);
        light.direction=light.type==="directional"?scale(direction,-1):direction;
      }else refreshLightDerived(light);
    }
  }
  function updateBoneGraph(c){
    const graph=c.nodeMap||new Map(), bones=new Map(), state=new Map();
    for(const o of c.objects) if(o.skin&&o.skin.bones) for(const b of o.skin.bones) bones.set(b.id,b);
    const resolve=b=>{
      const st=state.get(b.id);
      if(st===2) return b.matrix;
      if(st===1) return b.baseMatrix;
      state.set(b.id,1);
      let parent=b.parentMatrix||M4.ident();
      if(b.parentId){ if(bones.has(b.parentId)) parent=resolve(bones.get(b.parentId)); else if(graph.has(b.parentId)){ const p=graph.get(b.parentId); parent=p.transformMatrix||p.matrix; } }
      b.parentMatrix=parent;
      b.matrix=M4.mul(parent,M4.trs(b.animPos,b.animQuat,b.animScale));
      state.set(b.id,2);
      return b.matrix;
    };
    // Each skin has its own copy of a shared bone. Resolve the world pose
    // once per id and give every copy that pose before applying bind inverses.
    for(const o of c.objects) if(o.skin&&o.skin.bones) for(const b of o.skin.bones){
      const source=bones.get(b.id);
      b.matrix=resolve(source);
      b.parentMatrix=source.parentMatrix;
    }
  }
  // The animated TRS arrays are only written in place (assignComponent) or replaced by fresh
  // arrays (norm4, eulerToQuat), never shared with keyframe data, so a frame resets them by copy.
  function copyInto(dst,src){ if(!dst||dst.length!==src.length) return src.slice(); for(let i=0;i<src.length;i++) dst[i]=src[i]; return dst; }
  function applyAnimations(c,t){ const {objectById,lightById,cameraById,morphById,visibilityById,nodeById}=c.animationTargets; if(!c.materialAnimationMarked) markMaterialAnimation(c); if(c.camera) resetCameraAnim(c.camera); for(const l of c.lights||[]) resetLightAnim(l); for(const n of c.nodes||[]){ for(const state of n.visibilityStates||[]) state.visible=state.baseVisible; n.animPos=copyInto(n.animPos,n.basePosition); n.animEuler=copyInto(n.animEuler,n.baseEuler); n.animScale=copyInto(n.animScale,n.baseScale); n.animQuat=copyInto(n.animQuat,n.baseQuaternion); n.matrix=n.baseMatrix; } for(const o of c.objects){ o.animPos=copyInto(o.animPos,o.basePosition); o.animEuler=copyInto(o.animEuler,o.baseEuler); o.animScale=copyInto(o.animScale,o.baseScale); o.animQuat=copyInto(o.animQuat,o.baseQuaternion); o.matrix=o.baseMatrix; if(o.materialAnimated){ o.materialStamp=(o.materialStamp||0)+1; resetRenderableAnim(o); } else for(const s of o.visibilityStates) s.visible=s.baseVisible; if(o.hasMorphTargets){ o.morphWeights=o.baseMorphWeights.slice(); o.morphDirty=true; } if(o.skin){ o.skinDirty=true; for(const b of o.skin.bones){ b.animPos=copyInto(b.animPos,b.basePosition); b.animEuler=copyInto(b.animEuler,b.baseEuler); b.animScale=copyInto(b.animScale,b.baseScale); b.animQuat=copyInto(b.animQuat,b.baseQuaternion); b.matrix=b.baseMatrix; } } } for(const clip of c.animations){ const ct=clipTime(clip,t), ends=cubicEndings(clip,t); if(ct===null) continue; for(const tr of clip.tracks){ const v=sampleTrack(tr,ct,ends); if(v==null) continue; if(tr.property==="morph_target_influences"){ for(const o of (morphById.get(tr.target)||[])){ const k=tr.morphComponents?(tr.morphComponents[o.id]||0):(tr.component||0); if(k>0) o.morphWeights[k-1]=v[0]; else if(tr.morphComponents) continue; else o.morphWeights=v.slice(); o.morphDirty=true; } continue; } const lights=lightById.get(tr.target)||[]; if(tr.property==="visible"){ for(const s of (visibilityById.get(tr.target)||[])) s.visible=v[0]>=.5; for(const l of lights) setLightAnim(l,tr.property,v,tr.component||0); continue; } for(const l of lights) setLightAnim(l,tr.property,v,tr.component||0); for(const cam of (cameraById.get(tr.target)||[])) setCameraAnim(cam,tr.property,v,tr.component||0); const objs=objectById.get(tr.target)||[]; for(const o of objs) if(!setRenderableAnim(o,tr.property,v,tr.component||0)) setNodeAnim(o,tr.property,v,tr.component||0); for(const n of (nodeById.get(tr.target)||[])) setNodeAnim(n,tr.property,v,tr.component||0); } } updateTransformGraph(c); updateBoneGraph(c); updateViewAndLightPoses(c); for(const o of c.objects){ updateMorph(o); updateSkin(o); } }
  const MAX_DIR=4, MAX_POINT=4, MAX_SPOT=4, MAX_HEMI=4, MAX_RECT=4;
  // lighting() runs once per view, and its result is uploaded before the next call; the padded
  // uniform arrays it builds come from lighting.pool, which it rewinds on entry, so the
  // per-frame lighting allocates no arrays once the pool holds them.
  function padded3(items, limit, fn){ const pool=lighting.pool||(lighting.pool={arrays:[],slot:0}), n=limit*3; let out=pool.arrays[pool.slot]; if(!out||out.length!==n) out=pool.arrays[pool.slot]=new Array(n); pool.slot++; out.fill(0); for(let i=0;i<Math.min(limit,items.length);i++){ const v=fn(items[i]); out[i*3]=v[0]; out[i*3+1]=v[1]; out[i*3+2]=v[2]; } return out; }
  function padded2(items, limit, fn){ const pool=lighting.pool||(lighting.pool={arrays:[],slot:0}), n=limit*2; let out=pool.arrays[pool.slot]; if(!out||out.length!==n) out=pool.arrays[pool.slot]=new Array(n); pool.slot++; out.fill(0); for(let i=0;i<Math.min(limit,items.length);i++){ const v=fn(items[i]); out[i*2]=v[0]; out[i*2+1]=v[1]; } return out; }
  function padded1(items, limit, fn, fill=0){ const pool=lighting.pool||(lighting.pool={arrays:[],slot:0}); let out=pool.arrays[pool.slot]; if(!out||out.length!==limit) out=pool.arrays[pool.slot]=new Array(limit); pool.slot++; out.fill(fill); for(let i=0;i<Math.min(limit,items.length);i++) out[i]=fn(items[i]); return out; }
  function clipping(c){ const planes=c.clippingPlanes||[], out=new Array(16).fill(0); for(let i=0;i<Math.min(4,planes.length);i++){ const p=planes[i]; out[i*4]=p[0]; out[i*4+1]=p[1]; out[i*4+2]=p[2]; out[i*4+3]=p[3]; } return {count:Math.min(4,planes.length), planes:out}; }
  // WebGLClipping.beginShadows drops renderer planes. Add only the caster's local planes.
  const shadowClip=clipping({});
  function objectClipping(o,clip){ const locals=o.clippingPlanes; if(!locals||!locals.length||clip.count>=4) return clip; const planes=clip.planes.slice(); let count=clip.count; for(let i=0;i<locals.length&&count<4;i++,count++){ const p=locals[i], k=count*4; planes[k]=p[0]; planes[k+1]=p[1]; planes[k+2]=p[2]; planes[k+3]=p[3]; } return {count:count, planes:planes}; }
  // three.js runs fog_fragment after tonemapping_fragment and colorspace_fragment in every
  // ShaderLib shader, and uploads fogColor in the output colour space (WebGLMaterials.js:27,
  // getUnlitUniformColorSpace), so fog blends the encoded colour with the encoded fog colour
  // (fogOutput in the shaders). A case's fog never changes, so its uniforms are made once.
  function fog(c){ if(c.fogUniforms) return c.fogUniforms; const f=c.fog; if(!f) return c.fogUniforms={type:0,color:[0,0,0],near:1,far:1000,density:0}; const k=f.color, srgb=(c.outputColorSpaceMode||0)===1; return c.fogUniforms={type:f.type==="exp2"?2:1,color:srgb?[linearToSrgb(k[0]),linearToSrgb(k[1]),linearToSrgb(k[2])]:k,near:f.near==null?1:f.near,far:f.far||1000,density:f.density||0}; }
  function lighting(c,layerMask=null){ if(lighting.pool) lighting.pool.slot=0; const amb=[0,0,0], dirs=[], points=[], spots=[], hemis=[], rects=[], shadows=[]; const addShadow=(kind,index,l)=>{ if(l.shadowTexture&&shadows.length<shadowTextureSlots.length){ const pointMode=l.shadow&&l.shadow.type==="pointDynamic"; shadows.push({kind:kind,index:index,tex:l.shadowTexture,matrix:l.shadow.matrix,bias:l.shadow.bias==null?0.0015:l.shadow.bias,pcfRadius:l.shadow.pcfRadius==null?0:l.shadow.pcfRadius,texel:1/(l.shadow.size||64),mode:pointMode?1:0,pointPosition:l.position||[0,0,0],pointFar:l.shadow.far||1,pointMatrices:l.shadow.matrices||[]}); } }; for(const l of c.lights||[]){ if(!layerMatches(l,layerMask)) continue; if(l.visible===false||(l.visibilityStates||[]).some(s=>s.visible===false)) continue; const scaled=[l.color?.[0]*(l.intensity||0),l.color?.[1]*(l.intensity||0),l.color?.[2]*(l.intensity||0)]; if(l.type==="ambient"){ amb[0]+=scaled[0]; amb[1]+=scaled[1]; amb[2]+=scaled[2]; } else if(l.type==="directional" && dirs.length<MAX_DIR){ const idx=dirs.length; dirs.push({color:scaled,direction:l.direction}); addShadow(1,idx,l); } else if(l.type==="rectArea" && rects.length<MAX_RECT){ rects.push({color:scaled,position:l.position,forward:l.forward,u:l.u,v:l.v,size:[l.width||0,l.height||0]}); } else if(l.type==="point" && points.length<MAX_POINT){ const idx=points.length; points.push({color:scaled,position:l.position,distance:l.distance||0,decay:l.decay==null?2:l.decay}); addShadow(3,idx,l); } else if(l.type==="spot" && spots.length<MAX_SPOT){ const idx=spots.length; spots.push({color:scaled,position:l.position,direction:l.direction,distance:l.distance||0,decay:l.decay==null?2:l.decay,coneCos:l.coneCos,penumbraCos:l.penumbraCos}); addShadow(2,idx,l); } else if(l.type==="hemisphere" && hemis.length<MAX_HEMI){ hemis.push({sky:scaled,ground:[l.groundColor[0]*(l.intensity||0),l.groundColor[1]*(l.intensity||0),l.groundColor[2]*(l.intensity||0)],direction:l.direction}); } } return {ambient:amb,dirCount:dirs.length,dirColor:padded3(dirs,MAX_DIR,l=>l.color),direction:padded3(dirs,MAX_DIR,l=>l.direction),shadows:shadows,rectCount:rects.length,rectColor:padded3(rects,MAX_RECT,l=>l.color),rectPosition:padded3(rects,MAX_RECT,l=>l.position),rectForward:padded3(rects,MAX_RECT,l=>l.forward),rectU:padded3(rects,MAX_RECT,l=>l.u),rectV:padded3(rects,MAX_RECT,l=>l.v),rectSize:padded2(rects,MAX_RECT,l=>l.size),pointCount:points.length,pointColor:padded3(points,MAX_POINT,l=>l.color),pointPosition:padded3(points,MAX_POINT,l=>l.position),pointDistance:padded1(points,MAX_POINT,l=>l.distance),pointDecay:padded1(points,MAX_POINT,l=>l.decay,2),spotCount:spots.length,spotColor:padded3(spots,MAX_SPOT,l=>l.color),spotPosition:padded3(spots,MAX_SPOT,l=>l.position),spotDirection:padded3(spots,MAX_SPOT,l=>l.direction),spotDistance:padded1(spots,MAX_SPOT,l=>l.distance),spotDecay:padded1(spots,MAX_SPOT,l=>l.decay,2),spotConeCos:padded1(spots,MAX_SPOT,l=>l.coneCos),spotPenumbraCos:padded1(spots,MAX_SPOT,l=>l.penumbraCos),hemiCount:hemis.length,hemiSky:padded3(hemis,MAX_HEMI,l=>l.sky),hemiGround:padded3(hemis,MAX_HEMI,l=>l.ground),hemiDir:padded3(hemis,MAX_HEMI,l=>l.direction)}; }
  function uniform3v(p,name,val,required){ writeUniform(p,name,UNIFORM_VEC3,val,required); }
  function uniform2v(p,name,val,required){ writeUniform(p,name,UNIFORM_VEC2,val,required); }
  function uniform4v(p,name,val,required){ writeUniform(p,name,UNIFORM_VEC4,val,required); }
  function uniform1fv(p,name,val,required){ writeUniform(p,name,UNIFORM_FLOAT,val,required); }
  function uniform1iv(p,name,val,required){ writeUniform(p,name,UNIFORM_INT,val,required); }
  function uniform1f(p,name,val,required){ writeUniform(p,name,UNIFORM_FLOAT,val,required); }
  function uniform1i(p,name,val,required){ writeUniform(p,name,UNIFORM_INT,val,required); }
  function uniformMat3(p,name,val,required){ writeUniform(p,name,UNIFORM_MAT3,val,required); }
  function uniformMat4(p,name,val,required){ writeUniform(p,name,UNIFORM_MAT4,val,required); }
  // The bind and bone uniforms are read only under uUseSkin==1 (SKINNING_GLSL), and uBoneMatrices
  // only without the bone texture, so an unskinned draw writes neither.
  function bindSkinState(p,o){ const skinned=!!(o.shaderSkin||o.textureSkin); uniform1i(p,"uUseSkin",skinned?1:0); uniform1i(p,"uUseBoneTexture",o.textureSkin?1:0); if(!skinned) return; uniformMat4(p,"uBindMatrix",o.bindMatrix||IDENTITY4); uniformMat4(p,"uBindMatrixInverse",skinWorldPrefix(o)); if(o.textureSkin&&o.boneTex){ updateBoneTexture(o); uniform1i(p,"uBoneTexture",boneTextureUnit); uniform2v(p,"uBoneTextureSize",o.boneTex.sizeVector||(o.boneTex.sizeVector=[o.boneTex.size,o.boneTex.size])); } if(o.shaderSkin) uniformMat4(p,"uBoneMatrices[0]",skinMatrices(o)); }
  function shadowMatrices(shadows){ const out=[]; for(let i=0;i<2;i++) out.push(...((shadows[i]&&shadows[i].matrix)||M4.ident())); return out; }
  function shadowValues(shadows,key,fill){ const out=[]; for(let i=0;i<2;i++) out.push(shadows[i]&&shadows[i][key]!=null?shadows[i][key]:fill); return out; }
  function shadowPointPositions(shadows){ const out=[]; for(let i=0;i<2;i++) out.push(...((shadows[i]&&shadows[i].pointPosition)||[0,0,0])); return out; }
  function shadowPointMatrices(shadows,slot){ const s=shadows[slot], out=[]; for(let i=0;i<6;i++) out.push(...((s&&s.pointMatrices&&s.pointMatrices[i])||M4.ident())); return out; }
  // A view's lights are fixed while it draws, so their shadow uniforms are built once per list.
  function shadowUniforms(shadows){ return shadows.uniforms||(shadows.uniforms={matrices:shadowMatrices(shadows),bias:shadowValues(shadows,"bias",0.0015),pcfRadius:shadowValues(shadows,"pcfRadius",1),texel:shadowValues(shadows,"texel",0.015625),kind:shadowValues(shadows,"kind",0),index:shadowValues(shadows,"index",-1),mode:shadowValues(shadows,"mode",0),pointPositions:shadowPointPositions(shadows),pointFar:shadowValues(shadows,"pointFar",1),pointMatrices0:shadowPointMatrices(shadows,0),pointMatrices1:shadowPointMatrices(shadows,1)}); }
  function bindShadowMaps(shadows){ const n=Math.min(shadows.length,shadowTextureSlots.length,2); for(let i=0;i<n;i++){ const s=shadows[i]; if(!s||!s.tex) continue; bindTextureUnit(shadowTextureSlots[i],gl.TEXTURE_2D,s.tex); } }
  function shadowMapSamplers(p,shadows){ const n=Math.min(shadows.length,shadowTextureSlots.length,2); for(let i=0;i<n;i++){ const s=shadows[i]; if(!s||!s.tex) continue; const unit=shadowTextureSlots[i]; uniform1i(p,i===0?"uShadowMap0":"uShadowMap1",unit); } }
  function includeShadowPoint(bounds,p){ for(let k=0;k<3;k++){ bounds.min[k]=Math.min(bounds.min[k],p[k]); bounds.max[k]=Math.max(bounds.max[k],p[k]); } }
  function currentSkinMatrices(o){ if(!(o.skin&&o.skin.bones)) return null; const bind=o.bindMatrix||M4.ident(), bindInv=skinWorldPrefix(o); return o.skin.bones.map((b,i)=>M4.mul(M4.mul(bindInv,M4.mul(b.matrix,o.skin.bindInverses[i])),bind)); }
  function skinnedShadowPosition(o,vi,mats){ const p=o.positions||[], base=[p[3*vi],p[3*vi+1],p[3*vi+2]], idx=o.skin.indices, weights=o.skin.weights; let out=[0,0,0], weightSum=0; for(let k=0;k<4;k++){ const w=weights[4*vi+k]||0, bi=idx[4*vi+k]||0; if(!w||!mats[bi]) continue; const q=transformPoint(mats[bi],base); out[0]+=q[0]*w; out[1]+=q[1]*w; out[2]+=q[2]*w; weightSum+=w; } return weightSum>0?out.map(value=>value/weightSum):base; }
  function includeShadowObject(bounds,o,model){ const p=o.positions||[], skinMats=(o.shaderSkin||o.textureSkin)?currentSkinMatrices(o):null; for(let i=0;i<p.length;i+=3){ const local=skinMats?skinnedShadowPosition(o,i/3,skinMats):[p[i],p[i+1],p[i+2]]; includeShadowPoint(bounds,transformPoint(model,local)); } }
  function shadowBounds(visible){ const bounds={min:[Infinity,Infinity,Infinity],max:[-Infinity,-Infinity,-Infinity]}; for(const o of visible){ if(o.mode!=="triangles"||!(o.castShadow||o.receiveShadow)) continue; if(o.instanceMatrices&&o.instanceMatrices.length){ for(const im of o.instanceMatrices) includeShadowObject(bounds,o,M4.mul(o.matrix,im)); } else includeShadowObject(bounds,o,o.matrix); } if(!isFinite(bounds.min[0])) return {center:[0,0,0],radius:1}; const center=[(bounds.min[0]+bounds.max[0])*.5,(bounds.min[1]+bounds.max[1])*.5,(bounds.min[2]+bounds.max[2])*.5], half=[(bounds.max[0]-bounds.min[0])*.5,(bounds.max[1]-bounds.min[1])*.5,(bounds.max[2]-bounds.min[2])*.5]; return {center:center,radius:Math.max(Math.hypot(half[0],half[1],half[2]),1e-3)}; }
  function shadowSafeUp(dir){ return Math.abs(dir[1])>.99?[1,0,0]:[0,1,0]; }
  function perspectiveShadowPlanes(pos,center,radius){ const d=Math.hypot(pos[0]-center[0],pos[1]-center[1],pos[2]-center[2]), near=Math.max(d-radius,Math.max(radius,d)*1e-2,1e-4), far=Math.max(d+radius,near*(1+1e-6)); return {near:near,far:far}; }
  function directionalShadowMatrix(l,center,radius){ const pos=l.position||scale(l.direction||[0,1,0],1), tgt=l.target||[0,0,0], dir=norm(sub(pos,tgt)), eye=add(center,scale(dir,radius*2)), view=M4.lookAt(eye,center,shadowSafeUp(dir)), s=Math.max(radius*1.1,1e-3); return M4.mul(M4.orthographic(-s,s,-s,s,0.01,Math.max(radius*4,0.02)),view); }
  function spotShadowMatrix(l,center,radius){ const pos=l.position||[0,0,0]; let tgt=l.target||add(pos,l.direction||[0,-1,0]); if(Math.hypot(tgt[0]-pos[0],tgt[1]-pos[1],tgt[2]-pos[2])<1e-6) tgt=add(pos,[0,-1,0]); const dir=norm(sub(tgt,pos)), planes=perspectiveShadowPlanes(pos,center,radius), fov=Math.min(Math.max((l.angle||Math.PI/3)*2,1e-3),Math.PI*.9), view=M4.lookAt(pos,tgt,shadowSafeUp(dir)); return M4.mul(M4.perspective(fov,1,planes.near,planes.far),view); }
  function ensureDynamicShadowTarget(l){ if(!l.dynamicShadowTarget){ const size=Math.max(1,l.shadow&&l.shadow.size?l.shadow.size:64); l.dynamicShadowTarget=makeDynamicShadowTarget(size); } l.shadowTexture=l.dynamicShadowTarget.texture; return l.dynamicShadowTarget; }
  const pointShadowFaces=[
    {dir:[1,0,0],up:[0,-1,0],cell:[0,0]},
    {dir:[-1,0,0],up:[0,-1,0],cell:[1,0]},
    {dir:[0,1,0],up:[0,0,1],cell:[2,0]},
    {dir:[0,-1,0],up:[0,0,-1],cell:[3,0]},
    {dir:[0,0,1],up:[0,-1,0],cell:[0,1]},
    {dir:[0,0,-1],up:[0,-1,0],cell:[1,1]}
  ];
  function pointShadowFar(l,center,radius){ const pos=l.position||[0,0,0], bound=Math.hypot(pos[0]-center[0],pos[1]-center[1],pos[2]-center[2])+radius, ranged=l.distance&&l.distance>0?Math.min(bound,l.distance):bound; return Math.max(ranged,0.02); }
  function pointShadowMatrices(pos,far){ const near=Math.max(Math.min(far*0.01,0.1),1e-4), proj=M4.perspective(Math.PI/2,1,near,far); return pointShadowFaces.map(f=>M4.mul(proj,M4.lookAt(pos,add(pos,f.dir),f.up))); }
  function ensureDynamicPointShadowTarget(l){ if(!l.dynamicShadowTarget){ const size=Math.max(1,l.shadow&&l.shadow.size?l.shadow.size:64); l.dynamicShadowTarget=makeDynamicShadowTarget(size*4,size*2); l.dynamicShadowTarget.faceSize=size; } l.shadowTexture=l.dynamicShadowTarget.texture; return l.dynamicShadowTarget; }
  function bindShadowMaterialState(p,o,clip){ attrib(p,"aUv",o.uvBuf,2); attrib(p,"aUv2",o.uv2Buf,2); const objClip=objectClipping(o,clip||{count:0,planes:new Array(16).fill(0)}); uniform1i(p,"uShadowClipCount",objClip.count); uniform4v(p,"uShadowClipPlane[0]",objClip.planes); uniform1f(p,"uShadowAlphaTest",o.alphaTest||0); uniform1f(p,"uShadowOpacity",o.opacity==null?1:o.opacity); uniform1i(p,"uShadowMapTexCoord",texCoord(o.texture,0)); uniform1i(p,"uShadowAlphaTexCoord",texCoord(o.alphaTexture,0)); uniformTexMatrix(p,"uShadowMapMatrix",o.texture); uniformTexMatrix(p,"uShadowAlphaMatrix",o.alphaTexture); uniform1f(p,"uShadowUseMap",o.tex?1:0); uniform1f(p,"uShadowUseAlphaMap",o.alphaTex?1:0); uniform1i(p,"uShadowColorMap",0); uniform1i(p,"uShadowAlphaMap",1); bindTextureUnit(0,gl.TEXTURE_2D,o.tex||null); bindTextureUnit(1,gl.TEXTURE_2D,o.alphaTex||null); }
  function drawShadowCaster(o,viewProj,clip){ if(o.mode!=="triangles"||o.castShadow!==true) return; applySide(o); const p=skinProgramFor(o,depthProgram,depthSkinProgram,depthBoneProgram); useProgram(p); initAttribs(); attrib(p,"aPosition",o.posBuf); attrib(p,"aSkinIndex",o.skinIndexBuf,4); attrib(p,"aSkinWeight",o.skinWeightBuf,4); gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,o.idxBuf); const gpuInstanced=instanceAttribs(p,o); uniformMat4(p,"uViewProj",viewProj,REQUIRED); uniform1i(p,"uUseInstancing",gpuInstanced?1:0); bindSkinState(p,o); bindShadowMaterialState(p,o,clip); disableUnusedAttribs(); if(gpuInstanced){ uniformMat4(p,"uModel",o.matrix,REQUIRED); instancingExt.drawElementsInstancedANGLE(gl.TRIANGLES,o.count,o.indexType,drawOffset(o),o.instanceCount); } else if(o.instanceMatrices&&o.instanceMatrices.length){ for(const im of o.instanceMatrices){ uniformMat4(p,"uModel",M4.mul(o.matrix,im),REQUIRED); gl.drawElements(gl.TRIANGLES,o.count,o.indexType,drawOffset(o)); } } else { uniformMat4(p,"uModel",o.matrix,REQUIRED); gl.drawElements(gl.TRIANGLES,o.count,o.indexType,drawOffset(o)); } }
  function drawPointShadowCaster(o,viewProj,pos,far,clip){ if(o.mode!=="triangles"||o.castShadow!==true) return; applySide(o); const p=skinProgramFor(o,pointDepthProgram,pointDepthSkinProgram,pointDepthBoneProgram); useProgram(p); initAttribs(); attrib(p,"aPosition",o.posBuf); attrib(p,"aSkinIndex",o.skinIndexBuf,4); attrib(p,"aSkinWeight",o.skinWeightBuf,4); gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,o.idxBuf); const gpuInstanced=instanceAttribs(p,o); uniformMat4(p,"uViewProj",viewProj,REQUIRED); uniform1i(p,"uUseInstancing",gpuInstanced?1:0); uniform3v(p,"uPointShadowPos",pos,REQUIRED); uniform1f(p,"uPointShadowFar",far,REQUIRED); bindSkinState(p,o); bindShadowMaterialState(p,o,clip); disableUnusedAttribs(); if(gpuInstanced){ uniformMat4(p,"uModel",o.matrix,REQUIRED); instancingExt.drawElementsInstancedANGLE(gl.TRIANGLES,o.count,o.indexType,drawOffset(o),o.instanceCount); } else if(o.instanceMatrices&&o.instanceMatrices.length){ for(const im of o.instanceMatrices){ uniformMat4(p,"uModel",M4.mul(o.matrix,im),REQUIRED); gl.drawElements(gl.TRIANGLES,o.count,o.indexType,drawOffset(o)); } } else { uniformMat4(p,"uModel",o.matrix,REQUIRED); gl.drawElements(gl.TRIANGLES,o.count,o.indexType,drawOffset(o)); } }
  // A shadow map drawn last frame is still bound on its sampler unit; the same
  // texture is this pass's colour attachment, and sampling the attachment being
  // written is a feedback loop that fails every drawElements with
  // INVALID_OPERATION. Sampler bindings are re-established per frame by
  // bindShadowMaps, so dropping them here is safe.
  function unbindShadowMapTextures(){ for(const u of shadowTextureSlots){ selectTextureUnit(u); gl.bindTexture(gl.TEXTURE_2D,null); boundTextures[2*u]=null; } }
  function renderDynamicDirectionalShadow(l,visible,clip){ const target=ensureDynamicShadowTarget(l), b=shadowBounds(visible), m=directionalShadowMatrix(l,b.center,b.radius); l.shadow.matrix=m; unbindShadowMapTextures(); gl.bindFramebuffer(gl.FRAMEBUFFER,target.framebuffer); try{ gl.viewport(0,0,target.size,target.size); setBlending(false); setDepthTest(true); setDepthMask(true); gl.clearColor(1,1,1,1); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT); for(const o of visible) drawShadowCaster(o,m,clip); } finally { gl.bindFramebuffer(gl.FRAMEBUFFER,null); } }
  function renderDynamicSpotShadow(l,visible,clip){ const target=ensureDynamicShadowTarget(l), b=shadowBounds(visible), m=spotShadowMatrix(l,b.center,b.radius); l.shadow.matrix=m; unbindShadowMapTextures(); gl.bindFramebuffer(gl.FRAMEBUFFER,target.framebuffer); try{ gl.viewport(0,0,target.size,target.size); setBlending(false); setDepthTest(true); setDepthMask(true); gl.clearColor(1,1,1,1); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT); for(const o of visible) drawShadowCaster(o,m,clip); } finally { gl.bindFramebuffer(gl.FRAMEBUFFER,null); } }
  function renderDynamicPointShadow(l,visible,clip){ const target=ensureDynamicPointShadowTarget(l), b=shadowBounds(visible), pos=l.position||[0,0,0], far=pointShadowFar(l,b.center,b.radius), matrices=pointShadowMatrices(pos,far); l.shadow.matrix=M4.ident(); l.shadow.matrices=matrices; l.shadow.far=far; unbindShadowMapTextures(); gl.bindFramebuffer(gl.FRAMEBUFFER,target.framebuffer); try{ gl.viewport(0,0,target.width,target.height); setBlending(false); setDepthTest(true); setDepthMask(true); gl.clearColor(1,1,1,1); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT); for(let i=0;i<6;i++){ const f=pointShadowFaces[i]; gl.viewport(f.cell[0]*target.faceSize,f.cell[1]*target.faceSize,target.faceSize,target.faceSize); for(const o of visible) drawPointShadowCaster(o,matrices[i],pos,far,clip); } } finally { gl.bindFramebuffer(gl.FRAMEBUFFER,null); } }
  function updateDynamicShadows(c,visible,clip,layerMask=null){ if(!shadowTexturesEnabled) return; for(const l of c.lights||[]){ if(!layerMatches(l,layerMask)) continue; if(!(l.shadow&&isDynamicShadow(l.shadow))) continue; if(l.visible===false||(l.visibilityStates||[]).some(s=>s.visible===false)) continue; if(l.shadow.type==="directionalDynamic") renderDynamicDirectionalShadow(l,visible,clip); else if(l.shadow.type==="spotDynamic") renderDynamicSpotShadow(l,visible,clip); else if(l.shadow.type==="pointDynamic") renderDynamicPointShadow(l,visible,clip); } }
  // Per-draw state is cached the way three.js WebGLState caches it (enable/disable, useProgram,
  // setBlending, setFlipSided/setCullFace, depth test and mask, lineWidth all return when the
  // value is unchanged). resetGLState writes every cached state from known values and records
  // them, so a frame or view never trusts what the context held before it.
  const glCache={program:null,blend:false,cull:false,cullFace:0,frontFace:0,depthTest:true,depthMask:true,lineWidth:1};
  function useProgram(p){ if(glCache.program!==p){ gl.useProgram(p); glCache.program=p; } }
  // Texture bindings per unit and target, as WebGLState.bindTexture caches them (:1004-1036).
  const boundTextures=[]; let activeTextureUnit=-1;
  function selectTextureUnit(unit){ if(activeTextureUnit!==unit){ gl.activeTexture(gl.TEXTURE0+unit); activeTextureUnit=unit; } }
  function bindTextureUnit(unit,target,tex){ const key=2*unit+(target===gl.TEXTURE_CUBE_MAP?1:0); if(boundTextures[key]===tex) return; selectTextureUnit(unit); gl.bindTexture(target,tex); boundTextures[key]=tex; }
  function setCapability(cap,key,on){ if(glCache[key]!==on){ if(on) gl.enable(cap); else gl.disable(cap); glCache[key]=on; } }
  function setBlending(on){ setCapability(gl.BLEND,"blend",on); }
  function setDepthTest(on){ setCapability(gl.DEPTH_TEST,"depthTest",on); }
  function setDepthMask(on){ if(glCache.depthMask!==on){ gl.depthMask(on); glCache.depthMask=on; } }
  function setLineWidth(w){ if(glCache.lineWidth!==w){ gl.lineWidth(w); glCache.lineWidth=w; } }
  // three.js draws a mesh whose matrixWorld has a negative affine determinant with clockwise
  // front faces (WebGLRenderer.js:1200 frontFaceCW, WebGLState.js:754-763 setMaterial and
  // setFlipSided), for every side, so culling and gl_FrontFacing (the double-sided normal flip)
  // both follow the mirrored winding. It tests the object's world matrix only: an instance or
  // a split transparent instance (whose o.matrix bakes its instance matrix) is not compensated,
  // and a skinned mesh tests its own world matrix (transformMatrix), as Julia's
  // _world_mirrors_faces does. The viewer keeps BackSide as a culled front face with the
  // fragment shader's !gl_FrontFacing flip, which draws and shades the same faces as three.js's
  // flipped front face with FLIP_SIDED normals.
  function objectMirrored(o){ const m=o.transformMatrix||o.matrix; if(o.mirrorSource!==m){ o.mirrorSource=m; o.mirrored=M4.orientation3(m)<0; } return o.mirrored; }
  function setFrontFace(face){ if(glCache.frontFace!==face){ gl.frontFace(face); glCache.frontFace=face; } }
  function applySide(o){ if(o.mode!=="triangles"){ setCapability(gl.CULL_FACE,"cull",false); return; } setFrontFace(objectMirrored(o)?gl.CW:gl.CCW); if(o.side==="double"){ setCapability(gl.CULL_FACE,"cull",false); return; } setCapability(gl.CULL_FACE,"cull",true); const face=o.side==="back"?gl.FRONT:gl.BACK; if(glCache.cullFace!==face){ gl.cullFace(face); glCache.cullFace=face; } }
  // The fixed-function state a draw depends on is written from known values at the top of each
  // frame and around each view's shadow pass, instead of trusting whatever the context holds:
  // three.js writes all of it but depth range and sample coverage in WebGLState.reset
  // (:1207-1255) and re-establishes depth test, depth mask and colour mask after every render
  // (WebGLRenderer.js:1992-1998). Those two are written here as well because either one, left
  // hostile, can blank the canvas with no GL error. Per-object state (cull face, line width, depth
  // test and depth mask) is still set by draw(). Viewport and scissor are always reissued, never
  // cached: resizing the canvas changes the drawing buffer but not the stored viewport. The depth
  // function is the one every draw uses: three.js materials default to LessEqualDepth
  // (Material.js:211, applied per draw by WebGLState.setMaterial), as the CPU renderers' depth test.
  function resetGLState(){
    gl.bindFramebuffer(gl.FRAMEBUFFER,null);
    gl.disable(gl.SCISSOR_TEST); gl.disable(gl.STENCIL_TEST); gl.disable(gl.POLYGON_OFFSET_FILL);
    gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE); gl.disable(gl.SAMPLE_COVERAGE); gl.disable(gl.CULL_FACE);
    gl.colorMask(true,true,true,true); gl.depthMask(true); gl.depthFunc(gl.LEQUAL); gl.depthRange(0,1); gl.clearDepth(1);
    gl.frontFace(gl.CCW); gl.cullFace(gl.BACK); gl.polygonOffset(0,0); gl.sampleCoverage(1,false); gl.lineWidth(1);
    // Blending is NormalBlending for transparent materials only; opaque ones draw with blending
    // off (WebGLState.js setMaterial:765-767, setBlending:611-622 and :674-676).
    gl.blendEquation(gl.FUNC_ADD); gl.blendColor(0,0,0,0); gl.blendFuncSeparate(gl.SRC_ALPHA,gl.ONE_MINUS_SRC_ALPHA,gl.ONE,gl.ONE_MINUS_SRC_ALPHA);
    gl.enable(gl.DEPTH_TEST); gl.disable(gl.BLEND);
    gl.viewport(0,0,canvas.width,canvas.height); gl.scissor(0,0,canvas.width,canvas.height);
    glCache.program=null; glCache.blend=false; glCache.cull=false; glCache.cullFace=gl.BACK; glCache.frontFace=gl.CCW; glCache.depthTest=true; glCache.depthMask=true; glCache.lineWidth=1;
    boundTextures.length=0; activeTextureUnit=-1; genericAttribs.length=0;
  }
  function webLineWidth(w){ const lo=Math.max(lineWidthRange[0]||1,0.000001), hi=Math.max(lineWidthRange[1]||lo,lo), x=Number.isFinite(w)?w:1; return Math.min(Math.max(x,lo),hi); }
  function tone(c){ return {mode:c.toneMappingMode||0, exposure:c.toneExposure==null?1:c.toneExposure, output:c.outputColorSpaceMode||0}; }
  // three.js WebGLBackground.setClear (:239-243) converts the background colour from the linear
  // working space to the output colour space (getUnlitUniformColorSpace, UniformsUtils.js:128-136)
  // with ColorManagement LinearToSRGB (:211-215), and a clear colour is never tone-mapped.
  function linearToSrgb(x){ return x<0.0031308?x*12.92:1.055*Math.pow(x,0.41666)-0.055; }
  function backgroundClearColor(c){ if(c.clearColor) return c.clearColor; const b=c.background, srgb=(c.outputColorSpaceMode||0)===1; return c.clearColor=srgb?[linearToSrgb(b[0]),linearToSrgb(b[1]),linearToSrgb(b[2])]:[b[0],b[1],b[2]]; }
  function texCoord(t,def=0){ return t&&t.texCoord!=null?t.texCoord:def; }
  function textureColorSpace(t){ return t&&t.colorspace==="srgb"?1:0; }
  const IDENTITY3=Object.freeze([1,0,0,0,1,0,0,0,1]), IDENTITY4=Object.freeze(M4.ident()), ZERO_ENV_COLORS=Object.freeze(new Array(18).fill(0)), NO_SHADOWS=[], instanceNormalScratch=new Array(9);
  // The transpose is written into storage the texture keeps, so a draw allocates nothing for it.
  function texMatrix(t){ const tm=t&&t.matrix; if(!tm) return IDENTITY3; const out=t.__texMatrix||(t.__texMatrix=new Array(9)); out[0]=tm[0]; out[1]=tm[3]; out[2]=tm[6]; out[3]=tm[1]; out[4]=tm[4]; out[5]=tm[7]; out[6]=tm[2]; out[7]=tm[5]; out[8]=tm[8]; return out; }
  function uniformTexMatrix(p,name,t){ uniformMat3(p,name,texMatrix(t)); }
  // Matrices are replaced, never written in place, so a normal matrix is recomputed only when the
  // object's matrix is a different array (three.js computes it per object per render,
  // WebGLRenderer.js renderObject:2104).
  function objectNormalMatrix(o){ if(o.normalMatrixSource!==o.matrix){ o.normalMatrix=M4.normal3(o.matrix,o.normalMatrix||new Array(9)); o.normalMatrixSource=o.matrix; } return o.normalMatrix; }
  function viewNormalMatrix(state){ return state.viewNormal||(state.viewNormal=M4.normal3(state.view)); }
  function envColors(env){ return env?(env.flatColors||(env.flatColors=env.colors.flat())):ZERO_ENV_COLORS; }
  // Uniform writes are grouped by what they depend on, and a group is skipped when its program
  // already holds it, which is how three.js avoids re-uploading (WebGLRenderer.js setProgram:
  // refreshMaterial, :2391-2420, and the per-uniform cache in WebGLUniforms). The view group
  // (camera, fog, tone mapping and lights) is written once per program per view; the shadow
  // group once per receiver set; the material group, which reads only the object, is compared
  // as a recorded value sequence with the one the program last received. A recording runs the
  // same writer calls with UNIFORM_RECORDER as the program, so the two cannot disagree.
  function writeViewUniforms(p,state,light,fg,tm){
    uniformMat4(p,"uView",state.view,REQUIRED);
    uniformMat4(p,"uProj",state.proj,REQUIRED);
    uniform1i(p,"uToneMapping",tm.mode);
    uniform1f(p,"uToneExposure",tm.exposure);
    uniform1i(p,"uOutputColorSpace",tm.output);
    uniform3v(p,"uCamera",state.eye);
    uniform3v(p,"uFogColor",fg.color);
    uniform1i(p,"uFogType",fg.type);
    uniform1f(p,"uFogNear",fg.near);
    uniform1f(p,"uFogFar",fg.far);
    uniform1f(p,"uFogDensity",fg.density);
    uniformMat3(p,"uViewNormalMat",viewNormalMatrix(state));
    uniform1i(p,"uDepthOrthographic",state.camera&&state.camera.type==="orthographic"?1:0);
    uniform3v(p,"uCameraRight",state.basis.right);
    uniform3v(p,"uCameraUp",state.basis.up);
    uniform3v(p,"uAmbientColor",light.ambient);
    uniform3v(p,"uDirLight[0]",light.direction); uniform3v(p,"uDirColor[0]",light.dirColor); uniform1i(p,"uDirCount",light.dirCount);
    uniform3v(p,"uPointColor[0]",light.pointColor); uniform3v(p,"uPointPos[0]",light.pointPosition); uniform1i(p,"uPointCount",light.pointCount);
    uniform1fv(p,"uPointDistance[0]",light.pointDistance); uniform1fv(p,"uPointDecay[0]",light.pointDecay);
    uniform3v(p,"uSpotColor[0]",light.spotColor); uniform3v(p,"uSpotPos[0]",light.spotPosition); uniform3v(p,"uSpotDir[0]",light.spotDirection); uniform1i(p,"uSpotCount",light.spotCount);
    uniform1fv(p,"uSpotDistance[0]",light.spotDistance); uniform1fv(p,"uSpotDecay[0]",light.spotDecay); uniform1fv(p,"uSpotConeCos[0]",light.spotConeCos); uniform1fv(p,"uSpotPenumbraCos[0]",light.spotPenumbraCos);
    uniform3v(p,"uHemiSky[0]",light.hemiSky); uniform3v(p,"uHemiGround[0]",light.hemiGround); uniform3v(p,"uHemiDir[0]",light.hemiDir); uniform1i(p,"uHemiCount",light.hemiCount);
    uniform3v(p,"uRectColor[0]",light.rectColor); uniform3v(p,"uRectPos[0]",light.rectPosition); uniform3v(p,"uRectForward[0]",light.rectForward);
    uniform3v(p,"uRectU[0]",light.rectU); uniform3v(p,"uRectV[0]",light.rectV); uniform2v(p,"uRectSize[0]",light.rectSize); uniform1i(p,"uRectCount",light.rectCount);
  }
  function writeShadowUniforms(p,objShadows){
    const su=shadowUniforms(objShadows);
    uniform1i(p,"uShadowCount",objShadows.length);
    uniformMat4(p,"uShadowMatrix[0]",su.matrices);
    uniform1fv(p,"uShadowBias[0]",su.bias);
    uniform1iv(p,"uShadowPcfRadius[0]",su.pcfRadius);
    uniform1fv(p,"uShadowTexel[0]",su.texel);
    uniform1iv(p,"uShadowKind[0]",su.kind);
    uniform1iv(p,"uShadowLightIndex[0]",su.index);
    uniform1iv(p,"uShadowMode[0]",su.mode);
    uniform3v(p,"uShadowPointPos[0]",su.pointPositions);
    uniform1fv(p,"uShadowPointFar[0]",su.pointFar);
    uniformMat4(p,"uShadowPointMatrix0[0]",su.pointMatrices0);
    uniformMat4(p,"uShadowPointMatrix1[0]",su.pointMatrices1);
    shadowMapSamplers(p,objShadows);
  }
  function writeMaterialUniforms(p,o,transparent){
    uniform3v(p,"uColor",o.color,REQUIRED);
    uniform1f(p,"uOpacity",o.opacity,REQUIRED);
    // An opaque material writes alpha 1, as three.js opaque_fragment does under OPAQUE
    // (WebGLPrograms.js:264); MeshDepthMaterial's shader has no such step (depth.glsl.js:95-113).
    uniform1f(p,"uOpaque",transparent||o.materialType==="depth"?0:1,REQUIRED);
    if(o.mode==="triangles"){
      uniform1i(p,"uUseTangents",o.hasTangents?1:0);
      uniform1f(p,"uFlatShading",o.flatShading&&derivativesExt?1:0);
      uniform1i(p,"uMaterialMode",o.materialType==="normal"?1:(o.materialType==="depth"?2:(o.materialType==="toon"?3:(o.materialType==="matcap"?4:(o.materialType==="basic"?5:(o.materialType==="lambert"?6:(o.materialType==="phong"?7:0)))))));
      uniform1f(p,"uDepthNear",o.depthNear==null?0.1:o.depthNear);
      uniform1f(p,"uDepthFar",o.depthFar==null?100:o.depthFar);
      uniform1i(p,"uDepthPacking",o.depthPackingMode||0);
      uniform1f(p,"uToonSteps",o.toonSteps==null?3:o.toonSteps);
      uniform1f(p,"uUseMap",o.tex?1:0);
      uniform1f(p,"uUseAlphaMap",o.alphaTex?1:0);
      uniform1f(p,"uUseEmissiveMap",o.emissiveTex?1:0);
      uniform1f(p,"uUseAoMap",o.aoTex?1:0);
      uniform1f(p,"uUseLightMap",o.lightTex?1:0);
      uniform1f(p,"uUseRoughnessMap",o.roughnessTex?1:0);
      uniform1f(p,"uUseMetalnessMap",o.metalnessTex?1:0);
      uniform1f(p,"uUseNormalMap",o.normalTex&&(derivativesExt||o.hasTangents&&o.bumpScale==null)?1:0);
      uniform1f(p,"uUseClearcoatNormalMap",o.clearcoatNormalTex&&(derivativesExt||o.hasTangents&&o.normalTex)?1:0);
      uniform1f(p,"uUseMatcapMap",o.matcapTex?1:0);
      uniform1f(p,"uUseGradientMap",o.gradientTex?1:0);
      uniform1f(p,"uUsePhysicalScalarMap",o.physicalScalarTex?1:0);
      uniform1f(p,"uUseSheenColorMap",o.sheenColorTex?1:0);
      uniform1f(p,"uUsePhysicalScalar2Map",o.physicalScalar2Tex?1:0);
      uniform1f(p,"uUseSpecularColorMap",o.specularColorTex?1:0);
      uniform1f(p,"uUseGlossinessMap",o.glossinessPacked&&o.specularColorTex?1:0);
      uniform1f(p,"uUseClearcoatMap",o.physicalScalarTex&&o.clearcoatTexture?1:0);
      uniform1f(p,"uUseClearcoatRoughnessMap",o.physicalScalarTex&&o.clearcoatRoughnessTexture?1:0);
      uniform1f(p,"uUseTransmissionMap",o.physicalScalarTex&&o.transmissionTexture?1:0);
      uniform1f(p,"uUseSheenRoughnessMap",o.physicalScalarTex&&o.sheenRoughnessTexture?1:0);
      uniform1f(p,"uUseIridescenceMap",o.physicalScalar2Tex&&o.iridescenceTexture?1:0);
      uniform1f(p,"uUseIridescenceThicknessMap",o.physicalScalar2Tex&&o.iridescenceThicknessTexture?1:0);
      uniform1f(p,"uUseSpecularIntensityMap",o.physicalScalar2Tex&&o.specularIntensityTexture?1:0);
      uniform1f(p,"uUseThicknessMap",o.physicalScalar2Tex&&o.thicknessTexture?1:0);
      uniform1f(p,"uUseAnisotropyMap",o.physicalScalar2Tex&&!o.thicknessTexture&&o.anisotropyTexture?1:0);
      uniform1f(p,"uUseEnvMap",o.envTexture?1:0);
      uniform1f(p,"uUseEnvCubeMap",o.envCubeTex?1:0);
      uniform1i(p,"uMapTexCoord",texCoord(o.texture,0));
      uniform1i(p,"uAlphaTexCoord",texCoord(o.alphaTexture,0));
      uniform1i(p,"uEmissiveTexCoord",texCoord(o.emissiveTexture,0));
      uniform1i(p,"uAoTexCoord",texCoord(o.aoTexture,1));
      uniform1i(p,"uLightTexCoord",texCoord(o.lightTexture,1));
      uniform1i(p,"uRoughnessTexCoord",texCoord(o.roughnessTexture,0));
      uniform1i(p,"uMetalnessTexCoord",texCoord(o.metalnessTexture,0));
      uniform1i(p,"uNormalTexCoord",texCoord(o.normalTexture,0));
      uniform1i(p,"uClearcoatNormalTexCoord",texCoord(o.clearcoatNormalTexture,0));
      uniform1i(p,"uClearcoatTexCoord",texCoord(o.clearcoatTexture,0));
      uniform1i(p,"uClearcoatRoughnessTexCoord",texCoord(o.clearcoatRoughnessTexture,0));
      uniform1i(p,"uTransmissionTexCoord",texCoord(o.transmissionTexture,0));
      uniform1i(p,"uSheenRoughnessTexCoord",texCoord(o.sheenRoughnessTexture,0));
      uniform1i(p,"uIridescenceTexCoord",texCoord(o.iridescenceTexture,0));
      uniform1i(p,"uIridescenceThicknessTexCoord",texCoord(o.iridescenceThicknessTexture,0));
      uniform1i(p,"uSpecularIntensityTexCoord",texCoord(o.specularIntensityTexture,0));
      uniform1i(p,"uThicknessTexCoord",texCoord(o.thicknessTexture,0));
      uniform1i(p,"uAnisotropyTexCoord",texCoord(o.anisotropyTexture,0));
      uniform1i(p,"uSheenColorTexCoord",texCoord(o.sheenColorTexture,0));
      uniform1i(p,"uSpecularColorTexCoord",texCoord(o.specularColorTexture,0));
      uniform1i(p,"uMapColorSpace",textureColorSpace(o.texture));
      uniform1i(p,"uEmissiveColorSpace",textureColorSpace(o.emissiveTexture));
      uniform1i(p,"uMatcapColorSpace",textureColorSpace(o.matcapTexture));
      uniform1i(p,"uSheenColorSpace",textureColorSpace(o.sheenColorTexture));
      uniform1i(p,"uSpecularColorSpace",textureColorSpace(o.specularColorTexture));
      uniform3v(p,"uEmissive",o.emissive||[0,0,0]);
      uniform1f(p,"uEmissiveIntensity",o.emissiveIntensity==null?1:o.emissiveIntensity);
      uniform1f(p,"uAoIntensity",o.aoIntensity==null?1:o.aoIntensity);
      uniform1f(p,"uLightMapIntensity",o.lightMapIntensity==null?1:o.lightMapIntensity);
      uniform1f(p,"uEnvMapIntensity",o.envMapIntensity==null?1:o.envMapIntensity);
      uniform1f(p,"uAlphaTest",o.alphaTest||0);
      uniform1f(p,"uNormalScale",o.normalScale==null?1:o.normalScale);
      uniform1f(p,"uClearcoatNormalScale",o.clearcoatNormalScale==null?1:o.clearcoatNormalScale);
      uniform3v(p,"uEnvColor[0]",envColors(o.envTexture));
      uniform1f(p,"uRoughness",o.roughness==null?.65:o.roughness);
      uniform1f(p,"uMetalness",o.metalness||0);
      uniform1f(p,"uClearcoat",o.clearcoat||0);
      uniform1f(p,"uClearcoatRoughness",o.clearcoatRoughness||0);
      uniform1f(p,"uTransmission",o.transmission||0);
      uniform1f(p,"uThickness",o.thickness||0);
      uniform1f(p,"uAttenuationDistance",o.attenuationDistance||0);
      uniform3v(p,"uAttenuationColor",o.attenuationColor||[1,1,1]);
      uniform1f(p,"uIor",o.ior||1.5);
      uniform1f(p,"uDispersion",o.dispersion||0);
      uniform1f(p,"uSheen",o.sheen||0);
      uniform3v(p,"uSheenColor",o.sheenColor||[1,1,1]);
      uniform1f(p,"uSheenRoughness",o.sheenRoughness==null?1:o.sheenRoughness);
      uniform1f(p,"uIridescence",o.iridescence||0);
      uniform1f(p,"uIridescenceIor",o.iridescenceIor||1.3);
      uniform1f(p,"uIridescenceThickness",o.iridescenceThickness==null?400:o.iridescenceThickness);
      uniform1f(p,"uIridescenceThicknessMinimum",o.iridescenceThicknessMinimum==null?0:o.iridescenceThicknessMinimum);
      uniform1f(p,"uSpecularIntensity",o.specularIntensity==null?1:o.specularIntensity);
      uniform3v(p,"uSpecularColor",o.specularColor||[1,1,1]);
      uniform1f(p,"uAnisotropy",o.anisotropy||0);
      uniform1f(p,"uAnisotropyRotation",o.anisotropyRotation||0);
      uniform1f(p,"uGlossiness",o.glossiness==null?0.5:o.glossiness);
      uniform1f(p,"uShininess",o.shininess==null?32:o.shininess);
      uniformTexMatrix(p,"uMapMatrix",o.texture);
      uniformTexMatrix(p,"uAlphaMatrix",o.alphaTexture);
      uniformTexMatrix(p,"uEmissiveMatrix",o.emissiveTexture);
      uniformTexMatrix(p,"uAoMatrix",o.aoTexture);
      uniformTexMatrix(p,"uLightMatrix",o.lightTexture);
      uniformTexMatrix(p,"uRoughnessMatrix",o.roughnessTexture);
      uniformTexMatrix(p,"uMetalnessMatrix",o.metalnessTexture);
      uniformTexMatrix(p,"uNormalMatrix",o.normalTexture);
      uniformTexMatrix(p,"uClearcoatNormalMatrix",o.clearcoatNormalTexture);
      uniformTexMatrix(p,"uClearcoatMatrix",o.clearcoatTexture);
      uniformTexMatrix(p,"uClearcoatRoughnessMatrix",o.clearcoatRoughnessTexture);
      uniformTexMatrix(p,"uTransmissionMatrix",o.transmissionTexture);
      uniformTexMatrix(p,"uSheenRoughnessMatrix",o.sheenRoughnessTexture);
      uniformTexMatrix(p,"uIridescenceMatrix",o.iridescenceTexture);
      uniformTexMatrix(p,"uIridescenceThicknessMatrix",o.iridescenceThicknessTexture);
      uniformTexMatrix(p,"uSpecularIntensityMatrix",o.specularIntensityTexture);
      uniformTexMatrix(p,"uThicknessMatrix",o.thicknessTexture);
      uniformTexMatrix(p,"uAnisotropyMatrix",o.anisotropyTexture);
      uniformTexMatrix(p,"uSheenColorMatrix",o.sheenColorTexture);
      uniformTexMatrix(p,"uSpecularColorMatrix",o.specularColorTexture);
      if(o.tex) uniform1i(p,"uMap",0);
      if(o.alphaTex) uniform1i(p,"uAlphaMap",1);
      if(o.emissiveTex) uniform1i(p,"uEmissiveMap",2);
      if(o.aoTex) uniform1i(p,"uAoMap",3);
      if(o.lightTex) uniform1i(p,"uLightMap",4);
      if(o.roughnessTex) uniform1i(p,"uRoughnessMap",5);
      if(o.metalnessTex) uniform1i(p,"uMetalnessMap",6);
      if(o.normalTex) uniform1i(p,"uNormalMap",7);
      if(o.clearcoatNormalTex) uniform1i(p,"uClearcoatNormalMap",clearcoatNormalTextureUnit);
      if(o.matcapTex) uniform1i(p,"uRoughnessMap",5);
      if(o.gradientTex) uniform1i(p,"uRoughnessMap",5);
      if(o.physicalScalarTex) uniform1i(p,"uPhysicalScalarMap",8);
      if(o.physicalScalar2Tex) uniform1i(p,"uPhysicalScalar2Map",9);
      if(o.sheenColorTex) uniform1i(p,"uSheenColorMap",10);
      if(o.specularColorTex) uniform1i(p,"uSpecularColorMap",11);
      if(cubeTexturesEnabled){ const envTex=o.envCubeTex||defaultEnvCubeTex; uniform1i(p,"uEnvCubeMap",envCubeTextureUnit); uniform1f(p,"uEnvMaxLod",envTex.maxLod||0); }
    }
    if(o.mode==="points"){
      uniform1f(p,"uPointSize",o.pointSize);
      uniform1f(p,"uUsePointMap",o.tex?1:0);
      uniform1f(p,"uUsePointAlphaMap",o.alphaTex?1:0);
      uniform1f(p,"uPointAlphaTest",o.alphaTest||0);
      uniform1i(p,"uPointColorSpace",textureColorSpace(o.texture));
      uniformTexMatrix(p,"uPointMatrix",o.texture);
      uniformTexMatrix(p,"uPointAlphaMatrix",o.alphaTexture);
      if(o.tex) uniform1i(p,"uPointMap",0);
      if(o.alphaTex) uniform1i(p,"uPointAlphaMap",1);
    }
    if(o.mode==="sprite"){
      uniform2v(p,"uSpriteCenter",o.spriteCenter||[.5,.5]);
      uniform1f(p,"uSpriteRotation",o.spriteRotation||0);
      uniform1f(p,"uUseSpriteMap",o.tex?1:0);
      uniform1f(p,"uUseSpriteAlphaMap",o.alphaTex?1:0);
      uniform1f(p,"uSpriteAlphaTest",o.alphaTest||0);
      uniform1i(p,"uSpriteColorSpace",textureColorSpace(o.texture));
      uniformTexMatrix(p,"uSpriteMatrix",o.texture);
      uniformTexMatrix(p,"uSpriteAlphaMatrix",o.alphaTexture);
      if(o.tex) uniform1i(p,"uSpriteMap",0);
      if(o.alphaTex) uniform1i(p,"uSpriteAlphaMap",1);
    }
    if(o.mode==="lines"||o.mode==="line_loop"||o.mode==="line_strip"){
      uniform1f(p,"uLineDashed",o.lineDashed?1:0);
      uniform1f(p,"uDashSize",Math.max(0,o.dashSize||0));
      uniform1f(p,"uGapSize",Math.max(0,o.gapSize||0));
      uniform1f(p,"uDashScale",Math.max(0.0001,o.dashScale||1));
    }
  }
  const UNIFORM_RECORDER={values:[]};
  function recordUniform(name,value){ const out=UNIFORM_RECORDER.values; out.push(name); if(typeof value==="number"||typeof value==="boolean") out.push(value); else { const n=value!=null&&typeof value.length==="number"?value.length:0; out.push(n); for(let i=0;i<n;i++) out.push(value[i]); } }
  // The recording is kept on the object until applyAnimations, a texture refresh or an upload
  // changes what it reads (materialStamp), and on the program as the copy it last received.
  function materialRecord(o,transparent){
    if(o.materialRecord&&o.materialRecordStamp===o.materialStamp&&o.materialRecordTransparent===transparent) return o.materialRecord;
    UNIFORM_RECORDER.values=[];
    writeMaterialUniforms(UNIFORM_RECORDER,o,transparent);
    o.materialRecord=UNIFORM_RECORDER.values; o.materialRecordStamp=o.materialStamp; o.materialRecordTransparent=transparent;
    return o.materialRecord;
  }
  function sameRecord(a,b){ if(!a||a.length!==b.length) return false; for(let i=0;i<a.length;i++) if(a[i]!==b[i]) return false; return true; }
  function bindObjectTextures(o,objShadows){
    if(o.mode==="triangles"){
      if(o.tex) bindTextureUnit(0,gl.TEXTURE_2D,o.tex);
      if(o.alphaTex) bindTextureUnit(1,gl.TEXTURE_2D,o.alphaTex);
      if(o.emissiveTex) bindTextureUnit(2,gl.TEXTURE_2D,o.emissiveTex);
      if(o.aoTex) bindTextureUnit(3,gl.TEXTURE_2D,o.aoTex);
      if(o.lightTex) bindTextureUnit(4,gl.TEXTURE_2D,o.lightTex);
      if(o.roughnessTex) bindTextureUnit(5,gl.TEXTURE_2D,o.roughnessTex);
      if(o.metalnessTex) bindTextureUnit(6,gl.TEXTURE_2D,o.metalnessTex);
      if(o.normalTex) bindTextureUnit(7,gl.TEXTURE_2D,o.normalTex);
      if(o.clearcoatNormalTex) bindTextureUnit(clearcoatNormalTextureUnit,gl.TEXTURE_2D,o.clearcoatNormalTex);
      // Matcap and toon have no roughness map; their family map uses its unit.
      if(o.matcapTex) bindTextureUnit(5,gl.TEXTURE_2D,o.matcapTex);
      if(o.gradientTex) bindTextureUnit(5,gl.TEXTURE_2D,o.gradientTex);
      if(o.physicalScalarTex) bindTextureUnit(8,gl.TEXTURE_2D,o.physicalScalarTex);
      if(o.physicalScalar2Tex) bindTextureUnit(9,gl.TEXTURE_2D,o.physicalScalar2Tex);
      if(o.sheenColorTex) bindTextureUnit(10,gl.TEXTURE_2D,o.sheenColorTex);
      if(o.specularColorTex) bindTextureUnit(11,gl.TEXTURE_2D,o.specularColorTex);
      bindShadowMaps(objShadows);
      if(cubeTexturesEnabled) bindTextureUnit(envCubeTextureUnit,gl.TEXTURE_CUBE_MAP,(o.envCubeTex||defaultEnvCubeTex).texture);
    } else if(o.mode==="points"||o.mode==="sprite"){
      if(o.tex) bindTextureUnit(0,gl.TEXTURE_2D,o.tex);
      if(o.alphaTex) bindTextureUnit(1,gl.TEXTURE_2D,o.alphaTex);
    }
  }
  function draw(o,state,light,clip,fg,tm){
    const lineMode=o.mode==="lines"||o.mode==="line_loop"||o.mode==="line_strip", transparent=objectIsTransparent(o);
    applySide(o);
    setLineWidth(lineMode?webLineWidth(o.linewidth):1);
    setDepthTest(o.depthTest!==false);
    setDepthMask(o.depthWrite!==false);
    setBlending(transparent);
    const p=drawProgram(o), info=linkedProgramInfo(p);
    useProgram(p);
    initAttribs();
    attrib(p,"aPosition",o.posBuf);
    // As in three.js, which binds only the attributes a program's features read
    // (WebGLPrograms.getParameters: vertexColors, vertexUvs, vertexTangents), an object without
    // vertex colours reads the constant white, an object without textures no UV sets, an unlit
    // basic or depth material no normals, and only skinned objects their skin attributes.
    if(o.hasVertexColors) attrib(p,"aColor",o.colorBuf); else genericAttrib3(attributeLocation(p,"aColor"),1,1,1);
    if(lineMode) attrib(p,"aLineDistance",o.lineDistanceBuf,1);
    if(o.mode==="triangles"){ if(o.materialType!=="basic"&&o.materialType!=="depth") attrib(p,"aNormal",o.nrmBuf); if(o.hasTangents) attrib(p,"aTangent",o.tanBuf,4); if(o.textureList.length){ attrib(p,"aUv",o.uvBuf,2); attrib(p,"aUv2",o.uv2Buf,2); } }
    if(o.mode!=="points"&&o.mode!=="sprite"){ if(o.shaderSkin||o.textureSkin){ attrib(p,"aSkinIndex",o.skinIndexBuf,4); attrib(p,"aSkinWeight",o.skinWeightBuf,4); } bindSkinState(p,o); }
    if(o.mode==="sprite"){ attrib(p,"aUv",o.uvBuf,2); }
    const gpuInstanced=instanceAttribs(p,o);
    gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,o.idxBuf);
    uniformMat4(p,"uModel",o.matrix,REQUIRED);
    if(o.mode==="triangles") uniformMat3(p,"uNormalMat",objectNormalMatrix(o));
    // The vertex shader keeps the tangent handedness of baked geometry by the orientation of
    // everything that transforms the tangent. A mirrored world matrix is already undone by the
    // clockwise front face applySide set, as three.js draws it, so it must not count twice.
    // Written per draw, not in the material record: an animated world matrix can change it.
    if(o.mode==="triangles") uniform1f(p,"uFrontFaceCW",objectMirrored(o)?1:0);
    const objClip=objectClipping(o,clip);
    uniform1i(p,"uClipCount",objClip.count);
    uniform4v(p,"uClipPlane[0]",objClip.planes);
    uniform1i(p,"uUseInstancing",gpuInstanced?1:0);
    uniform1i(p,"uUseInstanceColor",(gpuInstanced&&o.instanceColorBuf)?1:0);
    if(info.viewState!==state||info.viewLight!==light||info.viewFog!==fg||info.viewTone!==tm){ info.viewState=null; writeViewUniforms(p,state,light,fg,tm); info.viewState=state; info.viewLight=light; info.viewFog=fg; info.viewTone=tm; }
    const objShadows=o.mode==="triangles"&&o.receiveShadow!==false?(light.shadows||NO_SHADOWS):NO_SHADOWS;
    if(o.mode==="triangles"&&info.shadowSet!==objShadows){ info.shadowSet=null; writeShadowUniforms(p,objShadows); info.shadowSet=objShadows; }
    const record=materialRecord(o,transparent);
    // Records are never changed once made, so an equal one is adopted and later frames compare
    // the two by identity.
    if(info.materialRecord!==record){ if(sameRecord(info.materialRecord,record)) o.materialRecord=info.materialRecord; else { info.materialRecord=null; writeMaterialUniforms(p,o,transparent); info.materialRecord=record; } }
    if(o.mode==="points") uniform1f(p,"uPointSizeAttenuation",(o.pointSizeAttenuation===false||(currentDrawCamera&&currentDrawCamera.type==="orthographic"))?0:1);
    if(o.mode==="points") uniform1f(p,"uPointReferenceDistance",Math.max(1e-6,currentDrawDistance));
    if(o.mode==="sprite") uniform1f(p,"uSpriteSizeAttenuation",(o.spriteSizeAttenuation===false&&currentDrawCamera&&currentDrawCamera.type!=="orthographic")?0:1);
    bindObjectTextures(o,objShadows);
    disableUnusedAttribs();
    const mode=o.mode==="points"?gl.POINTS:(o.mode==="lines"?gl.LINES:(o.mode==="line_loop"?gl.LINE_LOOP:(o.mode==="line_strip"?gl.LINE_STRIP:gl.TRIANGLES)));
    const offset=drawOffset(o);
    if(gpuInstanced){
      instancingExt.drawElementsInstancedANGLE(mode,o.count,o.indexType,offset,o.instanceCount);
    } else if(o.instanceMatrices&&o.instanceMatrices.length){
      const base=o.matrix.slice(), triangles=o.mode==="triangles";
      const instanceColorLoc=attributeLocation(p,"aInstanceColor");
      if(instanceColorLoc>=0){ disableAttribAt(instanceColorLoc); uniform1i(p,"uUseInstanceColor",1); }
      for(let instanceIndex=0;instanceIndex<o.instanceMatrices.length;instanceIndex++){
        const im=o.instanceMatrices[instanceIndex], color=o.instanceColors&&o.instanceColors[instanceIndex];
        if(instanceColorLoc>=0) genericAttrib3(instanceColorLoc,color?color[0]:1,color?color[1]:1,color?color[2]:1);
        const model=M4.mul(base,im);
        uniformMat4(p,"uModel",model,REQUIRED);
        if(triangles) uniformMat3(p,"uNormalMat",M4.normal3(model,instanceNormalScratch));
        gl.drawElements(mode,o.count,o.indexType,offset);
      }
      uniformMat4(p,"uModel",base,REQUIRED);
      if(triangles) uniformMat3(p,"uNormalMat",objectNormalMatrix(o));
      if(instanceColorLoc>=0){ genericAttrib3(instanceColorLoc,1,1,1); uniform1i(p,"uUseInstanceColor",0); }
    } else {
      gl.drawElements(mode,o.count,o.indexType,offset);
    }
  }
  const nav=document.getElementById("cases"), titleEl=document.getElementById("title"), subEl=document.getElementById("subtitle"), stats=document.getElementById("stats"), speedEl=document.getElementById("speed"), speedValue=document.getElementById("speedValue"), playToggle=document.getElementById("playToggle");
  let active=DATA.cases[0], yaw=.65, pitch=.53, dist=active.radius, orbitYawOffset=0, orbitPitchOffset=0, orbitDistScale=1, targetOffset=[0,0,0], currentDrawCamera=null, currentDrawDistance=1, dragging=false, panMode=false, dollyMode=false, pinchMode=false, lx=0, ly=0, pinchDist=0, pinchCenter=[0,0], animTime=0, lastFrameTime=performance.now()*.001, animSpeed=1, animPaused=false;
  // The runtime never knows the scene's units, so every orbit limit and every automatic clip plane is a
  // ratio of the case's fitted distance (active.baseDistance, the orbit distance setCase starts from):
  // the fitted view is always inside the zoom range, and near/far follow the current orbit distance.
  const ORBIT_ZOOM_IN_RATIO=1e-3, ORBIT_ZOOM_OUT_RATIO=1e3, ORBIT_NEAR_RATIO=1e-2, ORBIT_FAR_RADII=64, ORBIT_DEFAULT_HEIGHT_RATIO=.375;
  function orbitBaseDistance(){ const b=active.baseDistance; if(b>0&&isFinite(b)) return b; const r=active.radius; return r>0&&isFinite(r)?r:1; }
  function orbitDistanceLimits(){ const b=orbitBaseDistance(); return {min:b*ORBIT_ZOOM_IN_RATIO,max:b*ORBIT_ZOOM_OUT_RATIO}; }
  function clampOrbitDistance(d){ if(!(d>0&&isFinite(d))) return dist; const l=orbitDistanceLimits(); return Math.max(l.min,Math.min(l.max,d)); }
  function projectionClipPlanes(cam){ const d=Math.max(dist,orbitBaseDistance()*ORBIT_ZOOM_IN_RATIO); return {near:cam&&cam.near!=null?cam.near:d*ORBIT_NEAR_RATIO,far:cam&&cam.far!=null?cam.far:d+ORBIT_FAR_RADII*orbitBaseDistance()}; }
  // frameDiagnostics runs between frames, so its state fields are what the last frame left: a
  // state a frame sets and restores is not visible in it. Its probe draws restore every state
  // they change, so two calls in a row report the same state.
  window.__diff3dDebug={activeObjectCount:()=>activeVisibleCount(), activeDrawItemCount:()=>activeDrawItemCount(), activeViewCount:()=>activeViewCount(), animationTime:()=>animTime, animationSpeed:()=>animSpeed, animationPaused:()=>animPaused, orbitDistance:()=>dist, orbitDistanceLimits:()=>orbitDistanceLimits(), clipPlanes:()=>projectionClipPlanes(primaryCamera(active.camera)), targetOffset:()=>targetOffset.slice(), orbitAngles:()=>({yaw:yaw,pitch:pitch}), renderedFrames:()=>renderedFrames, lastRenderError:()=>lastRenderError, renderStopped:()=>renderFailureCount>=RENDER_FAILURE_LIMIT, glErrorFrames:()=>glErrorFrames, glErrorTotal:()=>glErrorTotal, glErrorDrainsSkipped:()=>glErrorDrainsSkipped, lastGlError:()=>lastGlError, drainGlErrors:()=>{ checkGlErrors("debug check"); return glErrorTotal; }, contextLost:()=>gl.isContextLost(), contextLostEvents:()=>contextLostEvents, contextRestoreCount:()=>contextRestoreCount, glRebuildCount:()=>glRebuildCount, contextLostFrames:()=>contextLostFrames, contextCreationError:()=>contextCreationError, lastContextEvent:()=>lastContextEvent, frameDiagnostics:()=>{ const cam=primaryCamera(active.camera), st=cameraViewState(cam,[0,0,canvas.width,canvas.height]), out={drawingBuffer:[gl.drawingBufferWidth,gl.drawingBufferHeight], canvas:[canvas.width,canvas.height], defaultFramebuffer:gl.getParameter(gl.FRAMEBUFFER_BINDING)===null, viewport:Array.from(gl.getParameter(gl.VIEWPORT)), scissorBox:Array.from(gl.getParameter(gl.SCISSOR_BOX)), scissorTest:gl.isEnabled(gl.SCISSOR_TEST), depthTest:gl.isEnabled(gl.DEPTH_TEST), depthFunc:gl.getParameter(gl.DEPTH_FUNC), depthRange:Array.from(gl.getParameter(gl.DEPTH_RANGE)), depthMask:gl.getParameter(gl.DEPTH_WRITEMASK), colorMask:Array.from(gl.getParameter(gl.COLOR_WRITEMASK)), cullFace:gl.isEnabled(gl.CULL_FACE), cullFaceMode:gl.getParameter(gl.CULL_FACE_MODE), frontFace:gl.getParameter(gl.FRONT_FACE), blend:gl.isEnabled(gl.BLEND), blendSrcRGB:gl.getParameter(gl.BLEND_SRC_RGB), blendDstRGB:gl.getParameter(gl.BLEND_DST_RGB), blendSrcAlpha:gl.getParameter(gl.BLEND_SRC_ALPHA), blendDstAlpha:gl.getParameter(gl.BLEND_DST_ALPHA), blendEquationRGB:gl.getParameter(gl.BLEND_EQUATION_RGB), blendEquationAlpha:gl.getParameter(gl.BLEND_EQUATION_ALPHA), blendColor:Array.from(gl.getParameter(gl.BLEND_COLOR)||[]), depthClear:gl.getParameter(gl.DEPTH_CLEAR_VALUE), colorClear:Array.from(gl.getParameter(gl.COLOR_CLEAR_VALUE)||[]), sampleCoverage:gl.isEnabled(gl.SAMPLE_COVERAGE), sampleCoverageValue:gl.getParameter(gl.SAMPLE_COVERAGE_VALUE), sampleCoverageInvert:gl.getParameter(gl.SAMPLE_COVERAGE_INVERT), alphaToCoverage:gl.isEnabled(gl.SAMPLE_ALPHA_TO_COVERAGE), sampleBuffers:gl.getParameter(gl.SAMPLE_BUFFERS), samples:gl.getParameter(gl.SAMPLES), polygonOffsetFill:gl.isEnabled(gl.POLYGON_OFFSET_FILL), polygonOffsetFactor:gl.getParameter(gl.POLYGON_OFFSET_FACTOR), polygonOffsetUnits:gl.getParameter(gl.POLYGON_OFFSET_UNITS), stencilTest:gl.isEnabled(gl.STENCIL_TEST), stencilBits:gl.getParameter(gl.STENCIL_BITS), depthBits:gl.getParameter(gl.DEPTH_BITS), dither:gl.isEnabled(gl.DITHER), lineWidth:gl.getParameter(gl.LINE_WIDTH), currentProgram:gl.getParameter(gl.CURRENT_PROGRAM)!==null, view:Array.from(st.view), proj:Array.from(st.proj), eye:Array.from(st.eye), programs:{}, objects:[]}; out.matricesFinite=out.view.concat(out.proj,out.eye).every(Number.isFinite); out.vertexAttribs=(()=>{ const r={}; for(const nm of ['aPosition','aInstanceMatrix0','aInstanceMatrix1','aInstanceMatrix2','aInstanceMatrix3']){ const loc=meshProgram?attributeLocation(meshProgram,nm):-1; if(loc<0){ r[nm]={location:loc}; continue; } try{ r[nm]={location:loc, enabled:gl.getVertexAttrib(loc,gl.VERTEX_ATTRIB_ARRAY_ENABLED), size:gl.getVertexAttrib(loc,gl.VERTEX_ATTRIB_ARRAY_SIZE), stride:gl.getVertexAttrib(loc,gl.VERTEX_ATTRIB_ARRAY_STRIDE), bound:!!gl.getVertexAttrib(loc,gl.VERTEX_ATTRIB_ARRAY_BUFFER_BINDING), current:Array.from(gl.getVertexAttrib(loc,gl.CURRENT_VERTEX_ATTRIB)||[])}; }catch(err){ r[nm]={threw:String(err)}; } } return r; })(); out.attribState=(()=>{ const r=[]; for(let i=0;i<maxVertexAttribs;i++){ const enabled=gl.getVertexAttrib(i,gl.VERTEX_ATTRIB_ARRAY_ENABLED), divisor=instancingExt?gl.getVertexAttrib(i,instancingExt.VERTEX_ATTRIB_ARRAY_DIVISOR_ANGLE):0; r.push({i, enabled, divisor, size:gl.getVertexAttrib(i,gl.VERTEX_ATTRIB_ARRAY_SIZE), bound:!!gl.getVertexAttrib(i,gl.VERTEX_ATTRIB_ARRAY_BUFFER_BINDING), trackedEnabled:enabledAttribs[i]===1, trackedDivisor:attribDivisors[i]}); } return r; })(); for(const [name,pr] of Object.entries({mesh:meshProgram,color:colorProgram,point:pointProgram,sprite:spriteProgram,depth:depthProgram,pointDepth:pointDepthProgram})){ if(!pr){ out.programs[name]=null; continue; } const cached={}, live={}; const pinfo=programInfo.get(pr); for(const a of ['aPosition','aColor','aNormal','aUv','aInstanceMatrix0','aInstanceMatrix1','aInstanceMatrix2','aInstanceMatrix3']){ cached[a]=pinfo?(pinfo.attributes.has(a)?pinfo.attributes.get(a).location:-1):'uncached'; live[a]=gl.getAttribLocation(pr,a); } const ucached={}, ulive={}; for(const u of ['uModel','uView','uProj','uColor','uCamera']){ ucached[u]=pinfo?(pinfo.uniforms.has(u)?'set':'null'):'uncached'; ulive[u]=gl.getUniformLocation(pr,u)===null?'null':'set'; } const uvals={}; for(const u of ['uModel','uView','uProj','uOpacity','uUseInstancing','uColor']){ const L=gl.getUniformLocation(pr,u); if(L===null){ uvals[u]='no-location'; continue; } const v=gl.getUniform(pr,L); uvals[u]=(v&&v.length!==undefined)?Array.from(v):v; } out.programs[name]={linked:gl.getProgramParameter(pr,gl.LINK_STATUS), uniformValues:uvals, link:pinfo?{id:pinfo.id, activeUniforms:new Set(pinfo.uniforms.values()).size, attributes:Array.from(pinfo.attributes.values(),a=>[a.name,a.location,a.locationSize]), unlocatable:pinfo.unlocatable.slice(), inactiveUniformsRequested:Array.from(pinfo.inactiveUniforms), inactiveAttributesRequested:Array.from(pinfo.inactiveAttributes), log:pinfo.log}:null, liveActiveAttributes:(()=>{ const r={}, n=gl.getProgramParameter(pr,gl.ACTIVE_ATTRIBUTES)||0; for(let i=0;i<n;i++){ const a=gl.getActiveAttrib(pr,i); if(a) r[a.name]={location:gl.getAttribLocation(pr,a.name),size:a.size,type:a.type}; } return r; })(), activeUniformCount:gl.getProgramParameter(pr,gl.ACTIVE_UNIFORMS), cachedAttribs:cached, liveAttribs:live, cachedUniforms:ucached, liveUniforms:ulive, poisoned:Object.keys(live).some(a=>cached[a]!=='uncached'&&cached[a]!==live[a]), uniformsPoisoned:Object.keys(ulive).some(u=>ucached[u]==='null'&&ulive[u]==='set')}; } for(const o of active.objects){ let posBytes=null, idxBytes=null; if(o.posBuf){ gl.bindBuffer(gl.ARRAY_BUFFER,o.posBuf); posBytes=gl.getBufferParameter(gl.ARRAY_BUFFER,gl.BUFFER_SIZE); } if(o.idxBuf){ gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,o.idxBuf); idxBytes=gl.getBufferParameter(gl.ELEMENT_ARRAY_BUFFER,gl.BUFFER_SIZE); } out.objects.push({mode:o.mode,count:o.count, indexType:o.indexType, offset:drawOffset(o), instanceCount:o.instanceCount||0, hasInstanceMatrices:!!(o.instanceMatrices&&o.instanceMatrices.length), instanceBuffer:!!o.instanceBuf, instanceBufCount:o.instanceBufCount||0, posBytes, idxBytes, side:o.side, visible:objectVisibleInCase(o,null), matrix:Array.from(o.matrix||[]), matrixFinite:Array.from(o.matrix||[]).every(Number.isFinite)}); } out.error=gl.getError();
  // Did anything rasterise at all? A fragment blended at zero alpha leaves the same
  // pixels as a frame that drew nothing, but it still writes depth. Draw a probe
  // behind the scene with GREATER and no depth writes: it appears only if something
  // already wrote a nearer depth than the cleared 1.0.
  const probeCaps=[gl.SCISSOR_TEST,gl.BLEND,gl.CULL_FACE,gl.STENCIL_TEST,gl.SAMPLE_COVERAGE,gl.SAMPLE_ALPHA_TO_COVERAGE,gl.POLYGON_OFFSET_FILL,gl.DEPTH_TEST], probeSaved={caps:probeCaps.map(c=>gl.isEnabled(c)), mask:Array.from(gl.getParameter(gl.COLOR_WRITEMASK)), range:Array.from(gl.getParameter(gl.DEPTH_RANGE)), func:gl.getParameter(gl.DEPTH_FUNC), depthMask:gl.getParameter(gl.DEPTH_WRITEMASK), viewport:Array.from(gl.getParameter(gl.VIEWPORT)), program:gl.getParameter(gl.CURRENT_PROGRAM), buffer:gl.getParameter(gl.ARRAY_BUFFER_BINDING)};
  out.depthProbe=(()=>{ try{
    const vs=gl.createShader(gl.VERTEX_SHADER);
    gl.shaderSource(vs,'attribute vec2 p;void main(){gl_Position=vec4(p,0.999,1.0);}');
    gl.compileShader(vs);
    const fs=gl.createShader(gl.FRAGMENT_SHADER);
    gl.shaderSource(fs,'precision mediump float;void main(){gl_FragColor=vec4(1.0,0.0,0.0,1.0);}');
    gl.compileShader(fs);
    const pr=gl.createProgram(); gl.attachShader(pr,vs); gl.attachShader(pr,fs); gl.linkProgram(pr);
    const buf=gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER,buf);
    gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([-1,-1,3,-1,-1,3]),gl.STATIC_DRAW);
    gl.useProgram(pr); const loc=gl.getAttribLocation(pr,'p');
    gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc,2,gl.FLOAT,false,0,0);
    // The probe sets every state that could hide its own triangle, so it cannot report nothing
    // rasterised because of a state the scene did not use. It never clears: the depth buffer it
    // tests against is the measurement, so the depth clear value is reported with the result.
    gl.disable(gl.SCISSOR_TEST); gl.disable(gl.BLEND); gl.disable(gl.CULL_FACE); gl.disable(gl.STENCIL_TEST); gl.disable(gl.SAMPLE_COVERAGE); gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE); gl.disable(gl.POLYGON_OFFSET_FILL);
    gl.colorMask(true,true,true,true); gl.depthRange(0,1);
    gl.enable(gl.DEPTH_TEST); gl.depthFunc(gl.GREATER); gl.depthMask(false);
    gl.viewport(0,0,canvas.width,canvas.height);
    gl.drawArrays(gl.TRIANGLES,0,3); gl.finish();
    const px=new Uint8Array(4);
    gl.readPixels(canvas.width>>1,canvas.height>>1,1,1,gl.RGBA,gl.UNSIGNED_BYTE,px);
    return {centre:Array.from(px), sceneWroteDepth:px[0]>200&&px[1]<20&&px[2]<20, depthClear:gl.getParameter(gl.DEPTH_CLEAR_VALUE), error:gl.getError()};
  }catch(err){ return {threw:String(err)}; } finally { resetAttribState(); } })();
  out.selfTest=(()=>{ try{ const vs=gl.createShader(gl.VERTEX_SHADER); gl.shaderSource(vs,'attribute vec2 p;void main(){gl_Position=vec4(p,0.0,1.0);}'); gl.compileShader(vs); const fs=gl.createShader(gl.FRAGMENT_SHADER); gl.shaderSource(fs,'precision mediump float;void main(){gl_FragColor=vec4(0.0,1.0,0.0,1.0);}'); gl.compileShader(fs); const pr=gl.createProgram(); gl.attachShader(pr,vs); gl.attachShader(pr,fs); gl.linkProgram(pr); const linked=gl.getProgramParameter(pr,gl.LINK_STATUS); const buf=gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER,buf); gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([-1,-1,3,-1,-1,3]),gl.STATIC_DRAW); const bytes=gl.getBufferParameter(gl.ARRAY_BUFFER,gl.BUFFER_SIZE); gl.useProgram(pr); const loc=gl.getAttribLocation(pr,'p'); gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc,2,gl.FLOAT,false,0,0); gl.disable(gl.DEPTH_TEST); gl.disable(gl.SCISSOR_TEST); gl.disable(gl.BLEND); gl.colorMask(true,true,true,true); gl.viewport(0,0,canvas.width,canvas.height); gl.drawArrays(gl.TRIANGLES,0,3); gl.finish(); const px=new Uint8Array(4); gl.readPixels(canvas.width>>1,canvas.height>>1,1,1,gl.RGBA,gl.UNSIGNED_BYTE,px); return {linked,attribLocation:loc,bufferBytes:bytes,centre:Array.from(px), error:gl.getError()}; }catch(err){ return {threw:String(err)}; } finally { resetAttribState(); } })(); probeCaps.forEach((c,i)=>probeSaved.caps[i]?gl.enable(c):gl.disable(c)); gl.colorMask(probeSaved.mask[0],probeSaved.mask[1],probeSaved.mask[2],probeSaved.mask[3]); gl.depthRange(probeSaved.range[0],probeSaved.range[1]); gl.depthFunc(probeSaved.func); gl.depthMask(probeSaved.depthMask); gl.viewport(probeSaved.viewport[0],probeSaved.viewport[1],probeSaved.viewport[2],probeSaved.viewport[3]); gl.useProgram(probeSaved.program); gl.bindBuffer(gl.ARRAY_BUFFER,probeSaved.buffer); return out; }};
  const pointers=new Map();
  for(const c of DATA.cases){ const b=document.createElement("button"); b.dataset.case=c.id; const strong=document.createElement("strong"); strong.textContent=c.title; const span=document.createElement("span"); span.textContent=c.subtitle; b.append(strong,span); b.onclick=()=>setCase(c.id); nav.appendChild(b); }
  function orbitStateFromVector(v){ const d=Math.max(1e-6,Math.hypot(v[0],v[1],v[2])); return {dist:d,yaw:Math.atan2(v[2],v[0]),pitch:Math.asin(Math.max(-1,Math.min(1,v[1]/d)))}; }
  function wrapPi(a){ return Math.atan2(Math.sin(a),Math.cos(a)); }
  // Meridian-tangent up vector for the orbit camera: unit-length and always
  // orthogonal to the view direction, so the lookAt basis never degenerates.
  // Equals [0,1,0] at the equator and rotates smoothly through both poles —
  // the camera tumbles over the top instead of stalling below it.
  function orbitUpVec(yaw_,pitch_){ return [-Math.sin(pitch_)*Math.cos(yaw_),Math.cos(pitch_),-Math.sin(pitch_)*Math.sin(yaw_)]; }
  function setOrbitFromVector(v){ const s=orbitStateFromVector(v); dist=s.dist; yaw=s.yaw; pitch=s.pitch; }
  function applyCameraOrbit(cam){ if(!cam) return; const s=orbitStateFromVector(sub(cam.position,cam.target)); yaw=s.yaw+orbitYawOffset; pitch=s.pitch+orbitPitchOffset; dist=Math.max(1e-6,s.dist*orbitDistScale); }
  function rememberCameraOrbitOffsets(){ const cam=primaryCamera(active.camera); if(!cam) return; const s=orbitStateFromVector(sub(cam.position,cam.target)); orbitYawOffset=yaw-s.yaw; orbitPitchOffset=pitch-s.pitch; orbitDistScale=dist/Math.max(s.dist,1e-6); }
  // A case without clips reaches its animation state in one applyAnimations, so later frames skip
  // it; setCase resets the camera pose, so the next frame applies it again.
  function setCase(id){ active=DATA.cases.find(c=>c.id===id); active.animationStateApplied=false; if(active.camera) resetCameraAnim(active.camera); const cam=primaryCamera(active.camera); if(cam){ setOrbitFromVector(sub(cam.position,cam.target)); } else { dist=active.radius; pitch=Math.asin(Math.max(-1,Math.min(1,(active.height==null?dist*ORBIT_DEFAULT_HEIGHT_RATIO:active.height)/Math.max(dist,1e-6)))); } active.baseDistance=dist; orbitYawOffset=0; orbitPitchOffset=0; orbitDistScale=1; targetOffset=[0,0,0]; titleEl.textContent=active.title; subEl.textContent=active.subtitle; document.querySelectorAll("button[data-case]").forEach(b=>b.classList.toggle("active",b.dataset.case===id)); }
  function resize(){ const r=canvas.getBoundingClientRect(), dpr=Math.min(devicePixelRatio||1,2); const w=Math.max(1,Math.round(r.width*dpr)), h=Math.max(1,Math.round(r.height*dpr)); if(canvas.width!==w||canvas.height!==h){ canvas.width=w; canvas.height=h; } }
  function cameraOrbitState(cam){
    if(!cam){ const target=add(active.target,targetOffset); return {target:target,eye:[target[0]+dist*Math.cos(pitch)*Math.cos(yaw),target[1]+dist*Math.sin(pitch),target[2]+dist*Math.cos(pitch)*Math.sin(yaw)],up:orbitUpVec(yaw,pitch),distance:dist}; }
    const v=sub(cam.position,cam.target), s=orbitStateFromVector(v), d=Math.max(1e-6,s.dist*orbitDistScale), py=s.pitch+orbitPitchOffset, yw=s.yaw+orbitYawOffset, target=add(cam.target,targetOffset);
    return {target:target,eye:orbitYawOffset===0&&orbitPitchOffset===0?add(target,scale(v,orbitDistScale)):[target[0]+d*Math.cos(py)*Math.cos(yw),target[1]+d*Math.sin(py),target[2]+d*Math.cos(py)*Math.sin(yw)],up:orbitYawOffset===0&&orbitPitchOffset===0?(cam.up||[0,1,0]):orbitUpVec(yw,py),distance:d};
  }
  function cameraProjection(cam,viewport){
    const viewportAspect=viewport&&viewport[3]>0?Math.max(1e-6,viewport[2]/viewport[3]):Math.max(1e-6,canvas.width/canvas.height), aspect=cam&&cam.aspect!=null?cam.aspect:viewportAspect, camZoom=cam&&cam.zoom!=null?Math.max(1e-6,cam.zoom):1, clip=projectionClipPlanes(cam), near=clip.near, far=clip.far;
    if(cam&&cam.type==="orthographic"){ const left=cam.left==null?-aspect:cam.left, right=cam.right==null?aspect:cam.right, bottom=cam.bottom==null?-1:cam.bottom, top=cam.top==null?1:cam.top, s=orbitDistScale/camZoom, cx=(left+right)*.5, cy=(bottom+top)*.5, hx=(right-left)*.5*s, hy=(top-bottom)*.5*s; return M4.orthographic(cx-hx,cx+hx,cy-hy,cy+hy,near,far); }
    const fov=cam&&cam.fov?cam.fov:active.fov, zoomedFov=2*Math.atan(Math.tan(fov*.5)/camZoom);
    return M4.perspective(zoomedFov,aspect,near,far);
  }
  function cameraViewState(cam,viewport){ const orbit=cameraOrbitState(cam), view=M4.lookAt(orbit.eye,orbit.target,orbit.up), forward=norm(sub(orbit.target,orbit.eye)); let cameraRight=norm(cross(forward,orbit.up)); if(!isFinite(cameraRight[0])) cameraRight=[1,0,0]; return {camera:cam,eye:orbit.eye,target:orbit.target,view:view,proj:cameraProjection(cam,viewport),basis:{right:cameraRight,up:cross(cameraRight,forward)},viewport:viewport,distance:orbit.distance}; }
  function arrayViewportBounds(cam){ let minX=Infinity,minY=Infinity,maxX=-Infinity,maxY=-Infinity; for(const v of cam.viewports||[]){ const x=Number(v[0])||0, y=Number(v[1])||0, w=Number(v[2])||0, h=Number(v[3])||0; if(w<=0||h<=0) continue; minX=Math.min(minX,x); minY=Math.min(minY,y); maxX=Math.max(maxX,x+w); maxY=Math.max(maxY,y+h); } if(!isFinite(minX)) return {x:0,y:0,w:canvas.width,h:canvas.height}; return {x:minX,y:minY,w:Math.max(1,maxX-minX),h:Math.max(1,maxY-minY)}; }
  function arrayViewport(cam,index){ const v=(cam.viewports||[])[index]; if(!v) return null; const b=arrayViewportBounds(cam), sx=canvas.width/b.w, sy=canvas.height/b.h, x0=Math.floor((v[0]-b.x)*sx), y0=Math.floor((v[1]-b.y)*sy), x1=Math.ceil((v[0]+v[2]-b.x)*sx), y1=Math.ceil((v[1]+v[3]-b.y)*sy), x=Math.max(0,Math.min(canvas.width,x0)), y=Math.max(0,Math.min(canvas.height,y0)), r=Math.max(x,Math.min(canvas.width,x1)), t=Math.max(y,Math.min(canvas.height,y1)); return r>x&&t>y?[x,canvas.height-t,r-x,t-y]:null; }
  const visibleScratch=[], viewVisibleScratch=[], viewScratch=[], opaqueScratch=[], transparentScratch=[], ORIGIN3=Object.freeze([0,0,0]);
  function cameraLayerMask(camera){ return camera&&camera.layerMask!=null?camera.layerMask:1; }
  function layerMatches(object,mask){ return mask==null||(((object.layerMask==null?1:object.layerMask)&mask)!==0); }
  function fillCameraViews(cam,out){ out.length=0; if(cam&&cam.type==="array"){ const cams=cam.cameras||[]; for(let i=0;i<cams.length;i++){ const vp=arrayViewport(cam,i); if(vp) out.push(cameraViewState(cams[i],vp)); } } else out.push(cameraViewState(primaryCamera(cam),[0,0,canvas.width,canvas.height])); return out; }
  function cameraViews(cam){ return fillCameraViews(cam,[]); }
  function activeViewCount(){ return fillCameraViews(active.camera,viewScratch).length; }
  function cameraEye(cam){ return cameraOrbitState(cam).eye; }
  function currentEye(){ return cameraEye(primaryCamera(active.camera)); }
  function lodMembershipVisible(path,choices){ if(choices==null) return true; for(const member of path||[]) if(choices.get(member[0])!==member[1]) return false; return true; }
  function objectVisibleInCase(o,lod){ if(o.instanceCount===0||!lodMembershipVisible(o.lodPath,lod)) return false; for(const state of o.visibilityStates||[]) if(state.visible===false) return false; return true; }
  function activeVisibleCount(){ const camera=primaryCamera(active.camera), lod=lodChoices(active,currentEye(),camera), mask=cameraLayerMask(camera); let count=0; for(const o of active.objects) if(objectVisibleInCase(o,lod)&&layerMatches(o,mask)) count++; return count; }
  function activeDrawItemCount(){ const views=cameraViews(active.camera); let count=0; for(const view of views){ const lod=lodChoices(active,view.eye,view.camera), mask=cameraLayerMask(view.camera); for(const o of active.objects) if(objectVisibleInCase(o,lod)&&layerMatches(o,mask)) count++; } return count; }
  function lodChoices(c,eye,camera=null,update=false){
    const cameraStates=c.lodCameraStates||(update?(c.lodCameraStates=new WeakMap()):new WeakMap()), key=camera||c;
    let state=cameraStates.get(key);
    if(!state){ state=new Map(); if(update) cameraStates.set(key,state); }
    const choices=new Map(), zoom=camera&&camera.zoom!=null?camera.zoom:1;
    for(const node of c.nodes||[]){
      const levels=node.lodLevels;
      if(!levels||!levels.length||node.lodAutoUpdate===false) continue;
      if(!lodMembershipVisible(node.lodPath,choices)||(node.visibilityStates||[]).some(s=>s.visible===false)) continue;
      const world=node.transformMatrix||node.matrix, distance=Math.hypot(eye[0]-world[12],eye[1]-world[13],eye[2]-world[14])/zoom;
      const current=state.has(node.id)?state.get(node.id):(node.lodInitialLevel||0); let chosen=levels[0].object;
      for(let i=1;i<levels.length;i++){
        const level=levels[i], wasVisible=current===level.object;
        const threshold=level.distance*(wasVisible?1-level.hysteresis:1);
        if(distance>=threshold) chosen=level.object; else break;
      }
      choices.set(node.id,chosen);
      if(update) state.set(node.id,chosen);
    }
    return choices;
  }
  function pointerList(){ return Array.from(pointers.values()); }
  function pointerCenter(ps){ return [(ps[0].x+ps[1].x)*.5,(ps[0].y+ps[1].y)*.5]; }
  function pointerDistance(ps){ return Math.hypot(ps[0].x-ps[1].x,ps[0].y-ps[1].y)||1; }
  function panBy(dx,dy){ const cam=primaryCamera(active.camera), cameraUp=cam&&cam.up&&orbitYawOffset===0&&orbitPitchOffset===0?cam.up:orbitUpVec(yaw,pitch), forward=norm([-Math.cos(pitch)*Math.cos(yaw),-Math.sin(pitch),-Math.cos(pitch)*Math.sin(yaw)]); let right=norm(cross(forward,cameraUp)); if(!isFinite(right[0])) right=[1,0,0]; const up=cross(right,forward), s=dist*.0015; targetOffset=add(targetOffset,add(scale(right,-dx*s),scale(up,dy*s))); }
  function zoomBy(f){ dist=clampOrbitDistance(dist*f); rememberCameraOrbitOffsets(); }
  speedEl.addEventListener("input",()=>{ animSpeed=Number(speedEl.value); speedValue.textContent=animSpeed.toFixed(2)+"x"; });
  playToggle.addEventListener("click",()=>{ animPaused=!animPaused; playToggle.textContent=animPaused?">":"||"; playToggle.title=animPaused?"Play animation":"Pause animation"; playToggle.setAttribute("aria-label",playToggle.title); });
  // three.js treats material.transparent as authoritative: opacity below one on an opaque
  // material is drawn opaque (WebGLRenderLists.js push:134, WebGLState.js setMaterial:765).
  function objectIsTransparent(o){ return o.transparent===true; }
  // Draw order follows three.js WebGLRenderLists.sort (:168-170): opaque items front to back by
  // painterSortStable (:1-29), transparent ones back to front by reversePainterSortStable
  // (:31-51). Diff3D has no renderOrder or group order, and its immutable materials carry no
  // creation id, so the shader program stands in for material.id. z is the clip-space z of the
  // bounding-sphere centre (a sprite's origin), as WebGLRenderer.js projectObject computes it
  // (:1890-1935); ties keep the object id order, and Array.prototype.sort is stable.
  function drawProgram(o){ return o.mode==="points"?pointProgram:(o.mode==="sprite"?spriteProgram:(o.mode==="triangles"?skinProgramFor(o,meshProgram,meshSkinProgram,meshBoneProgram):skinProgramFor(o,colorProgram,colorSkinProgram,colorBoneProgram))); }
  function renderDepth(o,pv){ const c=o.sortCenter||ORIGIN3, m=o.skin?(o.transformMatrix||o.matrix):o.matrix, x=m[0]*c[0]+m[4]*c[1]+m[8]*c[2]+m[12], y=m[1]*c[0]+m[5]*c[1]+m[9]*c[2]+m[13], z=m[2]*c[0]+m[6]*c[1]+m[10]*c[2]+m[14]; return pv[2]*x+pv[6]*y+pv[10]*z+pv[14]; }
  function painterSortStable(a,b){ if(a.renderProgramId!==b.renderProgramId) return a.renderProgramId-b.renderProgramId; if(a.renderVariant!==b.renderVariant) return a.renderVariant-b.renderVariant; if(a.renderZ!==b.renderZ) return a.renderZ-b.renderZ; return a.renderId-b.renderId; }
  function reversePainterSortStable(a,b){ if(a.renderZ!==b.renderZ) return b.renderZ-a.renderZ; return a.renderId-b.renderId; }
  function drawSceneView(state,visible,light,clip,fg,tm){ const vp=state.viewport||[0,0,canvas.width,canvas.height]; if(vp[2]<=0||vp[3]<=0) return 0; gl.viewport(vp[0],vp[1],vp[2],vp[3]); gl.scissor(vp[0],vp[1],vp[2],vp[3]); gl.enable(gl.SCISSOR_TEST); setDepthMask(true); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT); currentDrawCamera=state.camera; currentDrawDistance=state.distance; let drawn=0; opaqueScratch.length=0; transparentScratch.length=0; const pv=M4.mul(state.proj,state.view); for(const o of visible){ const z=renderDepth(o,pv); o.renderZ=Number.isNaN(z)?0:z; o.renderId=Number(o.id)||0; if(objectIsTransparent(o)) transparentScratch.push(o); else { o.renderProgramId=linkedProgramInfo(drawProgram(o)).id; o.renderVariant=(o.instanceMatrices&&o.instanceMatrices.length?2:0)+(o.skin?1:0); opaqueScratch.push(o); } } opaqueScratch.sort(painterSortStable); transparentScratch.sort(reversePainterSortStable); for(const o of opaqueScratch){ draw(o,state,light,clip,fg,tm); drawn++; } for(const o of transparentScratch){ draw(o,state,light,clip,fg,tm); drawn++; } return drawn; }
  // A frame that throws after the early clear leaves the canvas showing only the
  // background, so the loop re-arms and retries rather than dying on one bad frame.
  // The retry is bounded: a viewer that fails every frame would otherwise rewrite the
  // DOM and rethrow ~60 times a second forever. The limit only has to be larger than a
  // transient glitch and small enough to stop promptly; one successful frame resets it.
  const RENDER_FAILURE_LIMIT=8;
  let renderedFrames=0, renderFailureCount=0, lastRenderError=null;
  let renderScheduled=false, frameSerial=0;
  // A view that covers the whole canvas clears all of it itself, so the frame clear is skipped.
  function coversCanvas(vp){ return !!vp&&vp[0]===0&&vp[1]===0&&vp[2]===canvas.width&&vp[3]===canvas.height; }
  function scheduleRender(){ if(renderScheduled) return; renderScheduled=true; requestAnimationFrame(render); }
  function render(nowMs){ renderScheduled=false; if(contextLost||gl.isContextLost()){ contextLostFrames++; return; } let rendered=false, lost=false; const frameStartMs=performance.now(); try { if(needsGLRebuild){ initGLResources(); needsGLRebuild=false; } resize(); const now=(nowMs||performance.now())*.001, dt=Math.min(.08,Math.max(0,now-lastFrameTime)); lastFrameTime=now; if(!animPaused) animTime+=dt*animSpeed; frameSerial++; if(active.animations.length||!active.animationStateApplied){ applyAnimations(active,animTime); active.animationStateApplied=true; } const orbitCam=primaryCamera(active.camera); if(orbitCam) applyCameraOrbit(orbitCam); const eye=cameraEye(orbitCam), clip=clipping(active), fg=fog(active), tm=tone(active); visibleScratch.length=0; for(const o of active.objects) if(objectVisibleInCase(o,null)) visibleScratch.push(o); for(const o of visibleScratch) refreshObjectTextures(o); resetGLState(); const bg=backgroundClearColor(active); gl.clearColor(bg[0],bg[1],bg[2],1); let drawn=0; fillCameraViews(active.camera,viewScratch); if(!(viewScratch.length===1&&coversCanvas(viewScratch[0].viewport))) gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT); for(const state of viewScratch){ const mask=cameraLayerMask(state.camera), lod=lodChoices(active,state.eye,state.camera,true); viewVisibleScratch.length=0; for(const o of visibleScratch) if(objectVisibleInCase(o,lod)&&layerMatches(o,mask)) viewVisibleScratch.push(o); resetGLState(); updateDynamicShadows(active,viewVisibleScratch,shadowClip,mask); const light=lighting(active,mask); resetGLState(); gl.clearColor(bg[0],bg[1],bg[2],1); drawn+=drawSceneView(state,viewVisibleScratch,light,clip,fg,tm); } currentDrawCamera=null; gl.disable(gl.SCISSOR_TEST); setDepthMask(true); setDepthTest(true); if(gl.isContextLost()){ lost=true; return; } const drawnMs=performance.now(); if(drawnMs>=nextGlErrorDrainMs){ if(drawnMs-frameStartMs<GL_ERROR_DRAIN_FRAME_BUDGET_MS){ checkGlErrors("frame"); const drainDoneMs=performance.now(); nextGlErrorDrainMs=drainDoneMs+Math.max(GL_ERROR_DRAIN_INTERVAL_MS,(drainDoneMs-drawnMs)*GL_ERROR_DRAIN_BACKOFF); } else { glErrorDrainsSkipped++; nextGlErrorDrainMs=drawnMs+GL_ERROR_DRAIN_INTERVAL_MS; }; } stats.textContent=`\${drawn} draw items`; rendered=true; } catch(err){ if(gl.isContextLost()||(err&&err.contextLost)){ lost=true; return; } lastRenderError=(err&&err.message)?err.message:String(err); reportStartupError(err); throw err; } finally { if(rendered){ renderFailureCount=0; renderedFrames++; scheduleRender(); } else if(!lost&&++renderFailureCount<RENDER_FAILURE_LIMIT) scheduleRender(); } }
  canvas.addEventListener("contextmenu",e=>e.preventDefault());
  canvas.addEventListener("pointerdown",e=>{ canvas.focus(); dragging=true; pointers.set(e.pointerId,{x:e.clientX,y:e.clientY}); const ps=pointerList(); if(ps.length>=2){ pinchMode=true; dollyMode=false; pinchDist=pointerDistance(ps); pinchCenter=pointerCenter(ps); } else { pinchMode=false; dollyMode=e.button===1; panMode=e.button===2||e.shiftKey||e.ctrlKey||e.metaKey; lx=e.clientX; ly=e.clientY; } try{ canvas.setPointerCapture(e.pointerId); }catch(_){} });
  canvas.addEventListener("pointermove",e=>{ if(!dragging)return; if(pointers.has(e.pointerId)) pointers.set(e.pointerId,{x:e.clientX,y:e.clientY}); const ps=pointerList(); if(ps.length>=2){ const nd=pointerDistance(ps), nc=pointerCenter(ps); dist=clampOrbitDistance(dist*(pinchDist/nd)); panBy(nc[0]-pinchCenter[0],nc[1]-pinchCenter[1]); rememberCameraOrbitOffsets(); pinchDist=nd; pinchCenter=nc; return; } const dx=e.clientX-lx, dy=e.clientY-ly; lx=e.clientX; ly=e.clientY; if(dollyMode) zoomBy(Math.exp(dy*.003)); else if(panMode) panBy(dx,dy); else { yaw+=dx*.008; pitch=wrapPi(pitch+dy*.006); rememberCameraOrbitOffsets(); } });
  function updatePointerEndState(){ const ps=pointerList(); if(ps.length>=2){ pinchMode=true; dollyMode=false; pinchDist=pointerDistance(ps); pinchCenter=pointerCenter(ps); } else { dragging=ps.length>0; pinchMode=false; panMode=false; dollyMode=false; if(ps.length===1){ lx=ps[0].x; ly=ps[0].y; } } }
  function endPointer(e){ pointers.delete(e.pointerId); updatePointerEndState(); }
  canvas.addEventListener("pointerup",endPointer); canvas.addEventListener("pointercancel",endPointer); canvas.addEventListener("lostpointercapture",endPointer);
  function touchFallbackEnabled(e){ return !window.PointerEvent || e.__diff3dForceTouchFallback===true; }
  function touchKey(t){ return "touch:"+t.identifier; }
  function touchStart(e){ if(!touchFallbackEnabled(e)) return; e.preventDefault(); canvas.focus(); dragging=true; for(const t of Array.from(e.changedTouches||[])) pointers.set(touchKey(t),{x:t.clientX,y:t.clientY}); const ps=pointerList(); if(ps.length>=2){ pinchMode=true; dollyMode=false; panMode=false; pinchDist=pointerDistance(ps); pinchCenter=pointerCenter(ps); } else if(ps.length===1){ pinchMode=false; dollyMode=false; panMode=false; lx=ps[0].x; ly=ps[0].y; } }
  function touchMove(e){ if(!touchFallbackEnabled(e)) return; e.preventDefault(); if(!dragging) return; for(const t of Array.from(e.changedTouches||[])){ const id=touchKey(t); if(pointers.has(id)) pointers.set(id,{x:t.clientX,y:t.clientY}); } const ps=pointerList(); if(ps.length>=2){ const nd=pointerDistance(ps), nc=pointerCenter(ps); dist=clampOrbitDistance(dist*(pinchDist/nd)); panBy(nc[0]-pinchCenter[0],nc[1]-pinchCenter[1]); rememberCameraOrbitOffsets(); pinchDist=nd; pinchCenter=nc; return; } if(ps.length===1){ const dx=ps[0].x-lx, dy=ps[0].y-ly; lx=ps[0].x; ly=ps[0].y; yaw+=dx*.008; pitch=wrapPi(pitch+dy*.006); rememberCameraOrbitOffsets(); } }
  function touchEnd(e){ if(!touchFallbackEnabled(e)) return; e.preventDefault(); for(const t of Array.from(e.changedTouches||[])) pointers.delete(touchKey(t)); updatePointerEndState(); }
  canvas.addEventListener("touchstart",touchStart,{passive:false}); canvas.addEventListener("touchmove",touchMove,{passive:false}); canvas.addEventListener("touchend",touchEnd,{passive:false}); canvas.addEventListener("touchcancel",touchEnd,{passive:false});
  canvas.addEventListener("keydown",e=>{ const k=e.key; if(k==="ArrowLeft"){ panBy(-32,0); e.preventDefault(); } else if(k==="ArrowRight"){ panBy(32,0); e.preventDefault(); } else if(k==="ArrowUp"){ panBy(0,-32); e.preventDefault(); } else if(k==="ArrowDown"){ panBy(0,32); e.preventDefault(); } else if(k==="+"||k==="="){ zoomBy(.92); e.preventDefault(); } else if(k==="-"){ zoomBy(1.08); e.preventDefault(); } });
  canvas.addEventListener("wheel",e=>{ e.preventDefault(); zoomBy(1+Math.sign(e.deltaY)*.08); },{passive:false});
  const startupDrainStartMs=performance.now();
  checkGlErrors("startup");
  nextGlErrorDrainMs=performance.now()+Math.max(GL_ERROR_DRAIN_START_DELAY_MS,(performance.now()-startupDrainStartMs)*GL_ERROR_DRAIN_BACKOFF);
  viewerStarted=true;
  try { setCase(active.id); } finally { scheduleRender(); }
  </script>
</body>
</html>
"""
    rewrites = (
        "const scaled=[l.color?.[0]*(l.intensity||0),l.color?.[1]*(l.intensity||0),l.color?.[2]*(l.intensity||0)];" =>
            "const color=l.color||[1,1,1], scaled=[color[0]*(l.intensity||0),color[1]*(l.intensity||0),color[2]*(l.intensity||0)];",
        "const int MAX_DIR=4; const int MAX_POINT=4; const int MAX_SPOT=4; const int MAX_HEMI=4; const int MAX_RECT=4;" =>
            "const int MAX_DIR=$max_dir; const int MAX_POINT=$max_point; const int MAX_SPOT=$max_spot; const int MAX_HEMI=$max_hemi; const int MAX_RECT=$max_rect;$probe_glsl",
        "const MAX_DIR=4, MAX_POINT=4, MAX_SPOT=4, MAX_HEMI=4, MAX_RECT=4;" =>
            "const MAX_DIR=$max_dir, MAX_POINT=$max_point, MAX_SPOT=$max_spot, MAX_HEMI=$max_hemi, MAX_RECT=$max_rect;$probe_js",
    )
    all_rewrites = isempty(extra_rewrites) ? rewrites : (rewrites..., extra_rewrites...)
    render_order && (all_rewrites = (all_rewrites..., _WEB_RENDER_ORDER_REWRITES...))
    material_features &&
        (all_rewrites = (all_rewrites...,
                         _web_material_feature_rewrites(basic_specular_map,
                                                        env_map_rotation)...))
    env_map_rotation &&
        (all_rewrites = (all_rewrites..., _WEB_ENV_MAP_ROTATION_REWRITES...))
    phong_specular_strength &&
        (all_rewrites = (all_rewrites..., _WEB_PHONG_SPECULAR_STRENGTH_REWRITES...))
    three_tone_mapping = get(viewer_features, :three_tone_mapping, false)
    material_state &&
        (all_rewrites = (all_rewrites...,
                         (alpha_to_coverage ?
                              (three_tone_mapping ? _WEB_MATERIAL_STATE_THREE_TONE_A2C_REWRITES :
                                                    _WEB_MATERIAL_STATE_A2C_REWRITES) :
                              (three_tone_mapping ? _WEB_MATERIAL_STATE_THREE_TONE_REWRITES :
                                                    _WEB_MATERIAL_STATE_REWRITES))...))
    viewer_features.light_probes &&
        (all_rewrites = (all_rewrites..., _WEB_LIGHT_PROBE_REWRITES...))
    viewer_features.shadow_settings &&
        (all_rewrites = (all_rewrites..., _WEB_SHADOW_SETTING_REWRITES...))
    get(viewer_features, :shadow_material, false) &&
        (all_rewrites = (all_rewrites...,
                         _web_shadow_material_rewrites(viewer_features.shadow_settings)...))
    get(viewer_features, :distance_material, false) &&
        (all_rewrites = (all_rewrites..., _WEB_DISTANCE_MATERIAL_REWRITES...))
    get(viewer_features, :point_shadows, false) &&
        (all_rewrites = (all_rewrites..., _WEB_POINT_SHADOW_CELL_REWRITES...))
    viewer_features.camera_offsets &&
        (all_rewrites = (all_rewrites..., _WEB_CAMERA_OFFSET_REWRITES...))
    srgb_cube_background = get(viewer_features, :srgb_cube_background, false)
    (viewer_features.srgb_textures || srgb_cube_background) &&
        (all_rewrites = (all_rewrites..., _WEB_SRGB_TEXTURE_REWRITES...))
    srgb_cube_background &&
        (all_rewrites = (all_rewrites..., _WEB_SRGB_CUBE_REWRITES...))
    viewer_features.dfg_lut &&
        (all_rewrites = (all_rewrites..., _WEB_DFG_LUT_REWRITES...))
    get(viewer_features, :normal_maps, false) &&
        (all_rewrites = (all_rewrites..., _WEB_NORMAL_MAP_REWRITES...))
    get(viewer_features, :normal_scale_xy, false) &&
        (all_rewrites = (all_rewrites..., _WEB_NORMAL_SCALE_XY_REWRITES...))
    three_tone_mapping && !material_state &&
        (all_rewrites = (all_rewrites..., _WEB_THREE_TONE_MAPPING_REWRITES...))
    get(viewer_features, :bezier_tracks, false) &&
        (all_rewrites = (all_rewrites..., _WEB_BEZIER_TRACK_REWRITES...))
    get(viewer_features, :shader_material, false) &&
        (all_rewrites = (all_rewrites..., _WEB_SHADER_MATERIAL_REWRITES...))
    get(viewer_features, :posed_displacement, false) &&
        (all_rewrites = (all_rewrites..., _WEB_POSED_DISPLACEMENT_REWRITES...))
    get(viewer_features, :additive_clips, false) &&
        (all_rewrites = (all_rewrites..., _WEB_ADDITIVE_CLIP_REWRITES...))
    get(viewer_features, :zero_length_clips, false) &&
        (all_rewrites = (all_rewrites..., _WEB_ZERO_LENGTH_CLIP_REWRITES...))
    get(viewer_features, :pingpong_finish, false) &&
        (all_rewrites = (all_rewrites..., _WEB_PINGPONG_FINISH_REWRITES...))
    get(viewer_features, :environment_rotation, false) &&
        (all_rewrites = (all_rewrites..., _WEB_ENVIRONMENT_ROTATION_REWRITES...))
    if get(viewer_features, :background_texture, false)
        background_rewrites = three_tone_mapping ? _WEB_BACKGROUND_TEXTURE_THREE_TONE_REWRITES :
                                                   _WEB_BACKGROUND_TEXTURE_REWRITES
        all_rewrites = (all_rewrites..., background_rewrites...)
    end
    get(viewer_features, :scene_irradiance, false) &&
        (all_rewrites = (all_rewrites..., _WEB_SCENE_IRRADIANCE_REWRITES...))
    get(viewer_features, :shaded_wireframes, false) &&
        (all_rewrites = (all_rewrites..., _WEB_SHADED_WIREFRAME_REWRITES...))
    get(viewer_features, :stencil, false) &&
        (all_rewrites = (all_rewrites..., _WEB_STENCIL_REWRITES...))
    _web_write_rewritten(io, html, all_rewrites)
    return nothing
end

# Shaded wireframes (`_wireframe_shaded`): a "triangles" drawable flagged `wireframe` holds
# the edge index buffer and is drawn by the mesh program as GL lines, as three.js draws a
# wireframe with its material's program (WebGLRenderer.js renderBufferDirect). It casts no
# shadow and stays out of the shadow-camera bounds, as the "lines" drawable it replaces. A
# line is always front facing, so FLIP_SIDED (side "back") negates the normal matrix
# (defaultnormal_vertex.glsl.js), and DOUBLE_SIDED turns nothing.
const _WEB_SHADED_WIREFRAME_REWRITES = (
    "for(const o of visible){ if(o.mode!==\"triangles\"||!(o.castShadow||o.receiveShadow)) continue;" =>
        "for(const o of visible){ if(o.mode!==\"triangles\"||o.wireframe||!(o.castShadow||o.receiveShadow)) continue;",
    "function drawShadowCaster(o,viewProj,clip){" =>
        "function drawShadowCaster(o,viewProj,clip){ if(o.wireframe) return;",
    "function drawPointShadowCaster(o,viewProj,pos,far,clip){" =>
        "function drawPointShadowCaster(o,viewProj,pos,far,clip){ if(o.wireframe) return;",
    "  function objectNormalMatrix(o){ if(o.normalMatrixSource!==o.matrix){ o.normalMatrix=M4.normal3(o.matrix,o.normalMatrix||new Array(9));" =>
        "  function wireNormal3(o,m){ if(o.wireframe&&o.side===\"back\") for(let i=0;i<9;i++) m[i]=-m[i]; return m; }\n" *
        "  function objectNormalMatrix(o){ if(o.normalMatrixSource!==o.matrix){ o.normalMatrix=wireNormal3(o,M4.normal3(o.matrix,o.normalMatrix||new Array(9)));",
    "uniformMat3(p,\"uNormalMat\",M4.normal3(model,instanceNormalScratch));" =>
        "uniformMat3(p,\"uNormalMat\",wireNormal3(o,M4.normal3(model,instanceNormalScratch)));",
    "const mode=o.mode===\"points\"?gl.POINTS:" =>
        "const mode=o.wireframe?gl.LINES:o.mode===\"points\"?gl.POINTS:",
)

# three.js sorts both render lists by group order and renderOrder first
# (WebGLRenderLists.js:1-51). The viewer gets that sort only when an exported
# node has a non-zero order, so exports whose orders are all 0 keep the 2.0 page
# byte for byte; with every order 0 both sorts give the same draw order.
const _WEB_RENDER_ORDER_REWRITES = (
    "  // (:31-51). Diff3D has no renderOrder or group order, and its immutable materials carry no\n  // creation id, so the shader program stands in for material.id." =>
        "  // (:31-51), both keyed first by group order and renderOrder. Diff3D's immutable materials carry\n  // no creation id, so the shader program stands in for material.id.",
    "  function painterSortStable(a,b){ if(" =>
        "  function renderOrderCompare(a,b){ const ga=a.groupOrder||0, gb=b.groupOrder||0; if(ga!==gb) return ga<gb?-1:1; const ra=a.renderOrder||0, rb=b.renderOrder||0; return ra===rb?0:(ra<rb?-1:1); }\n  function painterSortStable(a,b){ const order=renderOrderCompare(a,b); if(order!==0) return order; if(",
    "  function reversePainterSortStable(a,b){ if(" =>
        "  function reversePainterSortStable(a,b){ const order=renderOrderCompare(a,b); if(order!==0) return order; if(",
)

# Viewer code for the round-3 material features (MaterialBlending and
# premultiplied_alpha, classic environment maps, alpha_hash, bump maps), spliced in only
# when an exported drawable uses one (`_web_cases_have_material_features`), so
# every other export keeps the 2.1 page byte for byte.
const _WEB_MATERIAL_FEATURE_REWRITES = (
    "uFrontFaceCW; varying vec3 vNormal,vWorld,vColor; varying vec4 vTangent; varying vec2" =>
        "uFrontFaceCW; uniform vec3 uClassicEnvCamera; uniform vec4 uClassicEnvVertex; varying vec3 vNormal,vWorld,vColor,vObjectPosition,vClassicReflect; varying vec4 vTangent; varying vec2",
    "skinnedTangent=tangentTransform*aTangent.xyz; vWorld=w.xyz; vViewZ=(uView*w).z; vUv=aUv" =>
        "skinnedTangent=tangentTransform*aTangent.xyz; vWorld=w.xyz; vObjectPosition=aPosition; vViewZ=(uView*w).z; vUv=aUv",
    "vNormal=safeNormal(uNormalMat*skinnedNormal);" =>
        "vNormal=safeNormal(uNormalMat*skinnedNormal); vClassicReflect=vec3(0.0); if(uClassicEnvVertex.x>0.5){ vec3 ci=normalize(w.xyz-uClassicEnvCamera); vec3 cn=vNormal*uClassicEnvVertex.w; vClassicReflect=uClassicEnvVertex.y>0.5?refract(ci,cn,uClassicEnvVertex.z):reflect(ci,cn); }",
    "  varying vec3 vNormal,vWorld,vColor; varying vec4 vTangent; varying vec2" =>
        "  varying vec3 vNormal,vWorld,vColor,vObjectPosition,vClassicReflect; varying vec4 vTangent; varying vec2",
    "uEnvColor[6];\n  uniform vec3" =>
        "uEnvColor[6];\n  uniform float uEnvCombine,uReflectivity,uRefractionRatio,uEnvRefraction,uAlphaHash,uUseBumpMap,uBumpScale;\n  uniform vec3",
    "dir.z>0.0?uEnvColor[4]:uEnvColor[5]; }\n  float rectNode(int" =>
        "dir.z>0.0?uEnvColor[4]:uEnvColor[5]; }\n  // envmap_fragment.glsl.js for MeshBasic/Lambert/Phong: the cube texel along the reflected or\n  // refracted view ray (x mirrored for a CubeTexture, WebGLMaterials.js:248-252) combined with\n  // the outgoing light by uEnvCombine (1 multiply, 2 mix, 3 add) and specularStrength*reflectivity.\n  // MeshBasic has no ENV_WORLDPOS (envmap_pars_fragment.glsl.js:6-10): its ray is the per-vertex\n  // vClassicReflect (envmap_vertex.glsl.js), interpolated and used unnormalized.\n  // alphahash_pars_fragment.glsl.js, verbatim: a hashed alpha threshold of the object-space position.\n  float hash2D(vec2 value){ return fract(1.0e4*sin(17.0*value.x+0.1*value.y)*(0.1+abs(sin(13.0*value.y+value.x)))); }\n  float hash3D(vec3 value){ return hash2D(vec2(hash2D(value.xy),value.z)); }\n  float getAlphaHashThreshold(vec3 position){ float maxDeriv=max(length(dFdx(position.xyz)),length(dFdy(position.xyz))); float pixScale=1.0/(0.05*maxDeriv); vec2 pixScales=vec2(exp2(floor(log2(pixScale))),exp2(ceil(log2(pixScale)))); vec2 alpha=vec2(hash3D(floor(pixScales.x*position.xyz)),hash3D(floor(pixScales.y*position.xyz))); float lerpFactor=fract(log2(pixScale)); float x=(1.0-lerpFactor)*alpha.x+lerpFactor*alpha.y; float a=min(lerpFactor,1.0-lerpFactor); vec3 cases=vec3(x*x/(2.0*a*(1.0-a)),(x-0.5*a)/(1.0-a),1.0-((1.0-x)*(1.0-x)/(2.0*a*(1.0-a)))); float threshold=(x<(1.0-a))?((x<a)?cases.x:cases.y):cases.z; return clamp(threshold,1.0e-6,1.0); }\n  vec3 classicEnvRay(vec3 c,vec3 d,float strength){ if(uEnvCombine<0.5) return c; vec3 e=envColor(vec3(-d.x,d.y,d.z),0.0); float k=strength*uReflectivity; if(uEnvCombine<1.5) return mix(c,c*e,k); if(uEnvCombine<2.5) return mix(c,e,k); return c+e*k; }\n  vec3 classicEnv(vec3 c,vec3 n,vec3 v,float strength){ if(uEnvCombine<0.5) return c; vec3 i=-v; return classicEnvRay(c,uEnvRefraction>0.5?refract(i,n,uRefractionRatio):reflect(i,n),strength); }\n  float rectNode(int",
    "vec3 mappedNormal(vec3 n, vec2 uv){ if(uUseNormalMap<0.5) return n;" =>
        "// bumpmap_pars_fragment.glsl.js dHdxy_fwd and perturbNormalArb on the world position, which\n  // the view rotation carries to three.js's view-space form; the bump map is in the normal-map\n  // slot and its red channel is read raw. A zero position or normal footprint stays zero.\n  vec3 bumpNormal(vec3 n, vec2 uv){ vec2 dSTdx=dFdx(uv), dSTdy=dFdy(uv); float hll=uBumpScale*texture2D(uNormalMap,uv).x; float dBx=uBumpScale*texture2D(uNormalMap,uv+dSTdx).x-hll; float dBy=uBumpScale*texture2D(uNormalMap,uv+dSTdy).x-hll; vec3 sx=safeNormal(dFdx(vWorld)), sy=safeNormal(dFdy(vWorld)); vec3 r1=cross(sy,n), r2=cross(n,sx); float fDet=dot(sx,r1)*(gl_FrontFacing?1.0:-1.0); vec3 grad=sign(fDet)*(dBx*r1+dBy*r2); return safeNormal(abs(fDet)*n-grad); }\n  vec3 mappedNormal(vec3 n, vec2 uv){ if(uUseNormalMap<0.5) return n; if(uUseBumpMap>0.5) return bumpNormal(n,uv);",
    "if(outAlpha<uAlphaTest) discard; vec3 base=uColor*vColor*tex.rgb" =>
        "if(outAlpha<uAlphaTest) discard; if(uAlphaHash>0.5&&outAlpha<getAlphaHashThreshold(vObjectPosition)) discard; vec3 base=uColor*vColor*tex.rgb",
    "bc=(uUseLightMap>0.5?lightMapIrradiance*RECIPROCAL_PI:vec3(1.0))*ambientOcclusion*base; gl_FragColor=vec4(fogOutput(bc,viewDistance)" =>
        "bc=(uUseLightMap>0.5?lightMapIrradiance*RECIPROCAL_PI:vec3(1.0))*ambientOcclusion*base; bc=classicEnvRay(bc,vClassicReflect,1.0); gl_FragColor=vec4(fogOutput(bc,viewDistance)",
    "c=c*(1.0-gClearcoat*Fcc)+(gCoatDirect+coatIndirect)*gClearcoat; } gl_FragColor=vec4(fogOutput(c,max(-vViewZ,0.0))" =>
        "c=c*(1.0-gClearcoat*Fcc)+(gCoatDirect+coatIndirect)*gClearcoat; } c=classicEnv(c,n,v,uUseSpecularColorMap>0.5?colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace).r:1.0); gl_FragColor=vec4(fogOutput(c,max(-vViewZ,0.0))",
    "(opaque_fragment.glsl.js:2-4).\n  function opaqueOutput(source)" =>
        "(opaque_fragment.glsl.js:2-4).\n  // A premultipliedAlpha material then scales its colour by alpha\n  // (premultiplied_alpha_fragment.glsl.js), except sprites, normals and depth, whose three.js\n  // shaders have no such step; the exporter clears the flag for those.\n  function opaqueOutput(source)",
    "float uOpaque; void shadeFragment()" =>
        "float uOpaque,uPremultipliedAlpha; void shadeFragment()",
    "gl_FragColor.a=1.0; }\"; }\n  const" =>
        "gl_FragColor.a=1.0; if(uPremultipliedAlpha>0.5) gl_FragColor.rgb*=gl_FragColor.a; }\"; }\n  const",
    ",[\"uModel\",\"uView\",\"uProj\",\"uColor\",\"uOpacity\",\"uOpaque\"]);\n    requireUniforms(" =>
        ",[\"uModel\",\"uView\",\"uProj\",\"uColor\",\"uOpacity\",\"uOpaque\",\"uPremultipliedAlpha\"]);\n    requireUniforms(",
    "geometry\");\n    o.idxBuf=buf(o.indices,gl.ELEMENT_ARRAY_BUFFER,o.indexType===gl.UNSIGNED_INT" =>
        "geometry\");\n    if(o.blend&&(o.blend.equation===0x8007||o.blend.equation===0x8008)&&!gl.getExtension(\"EXT_blend_minmax\")) throw new Error(\"EXT_blend_minmax is required for the min and max blend equations\");\n    o.idxBuf=buf(o.indices,gl.ELEMENT_ARRAY_BUFFER,o.indexType===gl.UNSIGNED_INT",
    "setCapability(gl.BLEND,\"blend\",on); }\n  function setDepthTest(on)" =>
        "setCapability(gl.BLEND,\"blend\",on); }\n  // A material's blend function (WebGLState.setBlending): o.blend is null for NormalBlending,\n  // {off:true} for NoBlending, else the colour equation and factors the exporter resolved. The\n  // alpha channel keeps ZERO/ONE so the destination alpha stays one, as on the CPU targets;\n  // NoBlending is therefore drawn as the replace function (ONE, ZERO) rather than with BLEND\n  // disabled, which would store the fragment alpha in the page-composited canvas.\n  function applyBlendFunction(o){\n    const b=o.blend;\n    setBlending(true);\n    const key=o.blendKey||(o.blendKey=b?(b.off?\"off\":[b.equation,b.src,b.dst].concat(b.color).join(\",\")):\"normal\");\n    if(glCache.blendKey===key) return;\n    if(b&&b.off){ gl.blendEquation(gl.FUNC_ADD); gl.blendColor(0,0,0,0); gl.blendFuncSeparate(gl.ONE,gl.ZERO,gl.ZERO,gl.ONE); }\n    else if(b){ gl.blendEquationSeparate(b.equation,gl.FUNC_ADD); gl.blendFuncSeparate(b.src,b.dst,gl.ZERO,gl.ONE); gl.blendColor(b.color[0],b.color[1],b.color[2],b.color[3]); }\n    else { gl.blendEquation(gl.FUNC_ADD); gl.blendColor(0,0,0,0); gl.blendFuncSeparate(gl.SRC_ALPHA,gl.ONE_MINUS_SRC_ALPHA,gl.ONE,gl.ONE_MINUS_SRC_ALPHA); }\n    glCache.blendKey=key;\n  }\n  function setDepthTest(on)",
    "glCache.blend=false; glCache.cull=false" =>
        "glCache.blend=false; glCache.blendKey=\"\"; glCache.cull=false",
    "uniform1f(p,\"uOpaque\",transparent||o.materialType===\"depth\"?0:1,REQUIRED);\n    if(o.mode===\"triangles\")" =>
        "uniform1f(p,\"uOpaque\",transparent||o.materialType===\"depth\"?0:1,REQUIRED);\n    uniform1f(p,\"uPremultipliedAlpha\",o.premultiplyColor?1:0,REQUIRED);\n    if(o.mode===\"triangles\")",
    "uniform1f(p,\"uEnvMapIntensity\",o.envMapIntensity==null?1:o.envMapIntensity);\n      uniform1f(p,\"uAlphaTest\",o.alphaTest||0)" =>
        "uniform1f(p,\"uEnvMapIntensity\",o.envMapIntensity==null?1:o.envMapIntensity);\n      uniform1f(p,\"uEnvCombine\",o.envCombine||0); uniform1f(p,\"uReflectivity\",o.reflectivity==null?1:o.reflectivity); uniform1f(p,\"uRefractionRatio\",o.refractionRatio==null?0.98:o.refractionRatio); uniform1f(p,\"uEnvRefraction\",o.envRefraction?1:0); uniform1f(p,\"uAlphaHash\",o.alphaHash&&derivativesExt?1:0); uniform1f(p,\"uUseBumpMap\",o.bumpScale==null||!derivativesExt?0:1); uniform1f(p,\"uBumpScale\",o.bumpScale||0);\n      uniform4v(p,\"uClassicEnvVertex\",[o.materialType===\"basic\"&&o.envCombine?1:0,o.envRefraction?1:0,o.refractionRatio==null?0.98:o.refractionRatio,o.side===\"back\"?-1:1]);\n      uniform1f(p,\"uAlphaTest\",o.alphaTest||0)",
    "setDepthMask(o.depthWrite!==false);\n    setBlending(transparent);\n    const" =>
        "setDepthMask(o.depthWrite!==false);\n    if(transparent) applyBlendFunction(o); else setBlending(false);\n    const",
    "no UV sets, an unlit\n    // basic or depth material no normals, and only skinned objects their" =>
        "no UV sets, a depth\n    // material or a basic material without an environment map no normals, and only skinned\n    // objects their",
    "if(o.mode===\"triangles\"){ if(o.materialType!==\"basic\"&&o.materialType!==\"depth\")" =>
        "if(o.mode===\"triangles\"){ if((o.materialType!==\"basic\"||o.envCombine)&&o.materialType!==\"depth\")",
    "uniform3v(p,\"uCamera\",state.eye);" =>
        "uniform3v(p,\"uCamera\",state.eye); uniform3v(p,\"uClassicEnvCamera\",state.eye);",
)

# gl.depthFunc values of `_DEPTH_FUNCS` (NEVER, ALWAYS, LESS, LEQUAL, EQUAL,
# GEQUAL, GREATER, NOTEQUAL), as WebGLState.setFunc maps three.js's constants.
const _WEB_GL_DEPTH_FUNCS = (0x0200, 0x0207, 0x0201, 0x0203, 0x0202, 0x0206, 0x0204, 0x0205)
const _WEB_GL_STENCIL_OPS = (0x1e00, 0x0000, 0x1e01, 0x1e02, 0x1e03, 0x150a, 0x8507, 0x8508)

# Whether a material's MaterialState draws as the default state does: every
# field but `name`, which does not render, equals the default (fog off for the
# materials three.js gives no fog).
function _web_material_state_renders_default(mat)
    mat isa AbstractMaterial || return true
    s = material_state(mat)
    d = mat isa Union{MeshNormalMaterial,MeshDepthMaterial} ? _NO_FOG_MATERIAL_STATE :
        _DEFAULT_MATERIAL_STATE
    return s.visible == d.visible && s.tone_mapped == d.tone_mapped &&
           s.color_write == d.color_write && s.depth_func === d.depth_func &&
           s.polygon_offset == d.polygon_offset &&
           (!s.polygon_offset || (s.polygon_offset_factor == 0 && s.polygon_offset_units == 0)) &&
           s.shadow_side === d.shadow_side && s.clip_intersection == d.clip_intersection &&
           s.clip_shadows == d.clip_shadows && !_material_dithers(mat) && s.fog == d.fog &&
           !s.alpha_to_coverage && !s.stencil_write
end

# The material state the viewer applies per draw (`_WEB_MATERIAL_STATE_REWRITES`),
# written only for a material whose state does not draw as the default, so other
# exports keep their data byte for byte.
function _web_write_material_state(io::IO, mat, num_buf)
    _web_material_state_renders_default(mat) && return nothing
    s = material_state(mat)
    s.visible || write(io, ",\"materialVisible\":false")
    write(io, ",\"materialState\":{\"depthFunc\":")
    _web_print_int(io, Int(_WEB_GL_DEPTH_FUNCS[findfirst(==(s.depth_func), _DEPTH_FUNCS)]))
    write(io, ",\"colorWrite\":", s.color_write ? "true" : "false")
    if s.polygon_offset
        write(io, ",\"polygonOffset\":[")
        _js_write_num(io, s.polygon_offset_factor, num_buf)
        write(io, ',')
        _js_write_num(io, s.polygon_offset_units, num_buf)
        write(io, ']')
    end
    write(io, ",\"toneMapped\":", s.tone_mapped ? "true" : "false")
    write(io, ",\"fog\":", s.fog && !(mat isa Union{MeshNormalMaterial,MeshDepthMaterial}) ? "true" : "false")
    write(io, ",\"dithering\":", _material_dithers(mat) ? "true" : "false")
    if s.shadow_side !== nothing
        write(io, ",\"shadowSide\":")
        _js_write_str(io, String(s.shadow_side))
    end
    write(io, ",\"clipShadows\":", s.clip_shadows ? "true" : "false")
    write(io, ",\"clipIntersection\":", s.clip_intersection ? "true" : "false")
    s.alpha_to_coverage && write(io, ",\"alphaToCoverage\":true")
    if s.stencil_write
        write(io, ",\"stencil\":{\"writeMask\":")
        _web_print_int(io, Int(s.stencil_write_mask))
        write(io, ",\"func\":")
        _web_print_int(io, Int(_WEB_GL_DEPTH_FUNCS[findfirst(==(s.stencil_func), _DEPTH_FUNCS)]))
        write(io, ",\"ref\":")
        _web_print_int(io, Int(s.stencil_ref))
        write(io, ",\"funcMask\":")
        _web_print_int(io, Int(s.stencil_func_mask))
        for (field, op) in ((",\"fail\":", s.stencil_fail),
                            (",\"zFail\":", s.stencil_z_fail),
                            (",\"zPass\":", s.stencil_z_pass))
            write(io, field)
            _web_print_int(io, Int(_WEB_GL_STENCIL_OPS[findfirst(==(op), _STENCIL_OPS)]))
        end
        write(io, '}')
    end
    write(io, '}')
    return nothing
end

# A node's material or material array (a function barrier: no per-node tuple).
function _web_material_slot_has_state(mats::AbstractVector)
    for m in mats
        _web_material_state_renders_default(m) || return true
    end
    return false
end
_web_material_slot_has_state(mat) = !_web_material_state_renders_default(mat)

# Whether any node of the export cases, visible or not (including LOD levels),
# has a material whose state needs `_WEB_MATERIAL_STATE_REWRITES`.
_web_node_has_material_state(node::AbstractObject3D) =
    _web_node_any_material(_web_material_slot_has_state, node)

# Viewer code for MaterialState (WebGLState.setMaterial and the material
# shader chunks): the depth function, colour mask and polygon offset of each
# draw (restored after it), per-material tone mapping, fog and dithering
# (tonemapping_fragment, fog_fragment, dithering_pars_fragment.glsl.js with
# common.glsl.js rand), invisible materials, clipIntersection for the material
# planes, and shadowSide and clipShadows in the dynamic shadow pass. Spliced in
# only for exports that use it, so other pages stay byte for byte.
const _WEB_MATERIAL_STATE_REWRITES = (
    "vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c;" =>
        "uniform float uMatToneMapped,uMatFog,uMatDither; vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0||uMatToneMapped<0.5) return c;",
    "vec3 fogOutput(vec3 c,float d){ return mix(outputColor(toneMap(c)),uFogColor,fogFactor(d)); }" =>
        "highp float ditherRand(const in vec2 uv){ const highp float a=12.9898, b=78.233, c=43758.5453; highp float dt=dot(uv.xy,vec2(a,b)), sn=mod(dt,3.141592653589793); return fract(sin(sn)*c); } " *
        "vec3 fogOutput(vec3 c,float d){ vec3 o=mix(outputColor(toneMap(c)),uFogColor,uMatFog>0.5?fogFactor(d):0.0); if(uMatDither>0.5){ vec3 s=vec3(0.25/255.0,-0.25/255.0,0.25/255.0); o+=mix(2.0*s,-2.0*s,ditherRand(gl_FragCoord.xy)); } return o; }",
    "bool clipped(vec3 p){ for(int i=0;i<MAX_CLIP;i++){ if(i>=uClipCount) break; vec4 pl=uClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; }" =>
        "uniform int uClipIntersectFrom; bool clipped(vec3 p){ bool inter=uClipIntersectFrom<uClipCount; for(int i=0;i<MAX_CLIP;i++){ if(i>=uClipCount) break; vec4 pl=uClipPlane[i]; bool outside=dot(pl.xyz,p)+pl.w<0.0; if(i<uClipIntersectFrom){ if(outside) return true; } else if(!outside) inter=false; } return inter; }",
    "function objectVisibleInCase(o,lod){ if(o.instanceCount===0||" =>
        "function objectVisibleInCase(o,lod){ if(o.materialVisible===false||o.instanceCount===0||",
    "  function draw(o,state,light,clip,fg,tm){" =>
        "  // A clipIntersection material's planes follow the renderer planes in the uniform array.\n" *
        "  function clipIntersectFrom(o,clip,objClip){ const s=o.materialState; return s&&s.clipIntersection&&objClip.count-clip.count>1?clip.count:objClip.count; }\n" *
        "  function applyMaterialState(p,o){ const s=o.materialState; uniform1f(p,\"uMatToneMapped\",s&&s.toneMapped===false?0:1); uniform1f(p,\"uMatFog\",s&&s.fog===false?0:1); uniform1f(p,\"uMatDither\",s&&s.dithering?1:0); if(!s) return; gl.depthFunc(s.depthFunc); if(s.colorWrite===false) gl.colorMask(false,false,false,false); if(s.polygonOffset&&(o.mode===\"triangles\"||o.mode===\"sprite\")){ gl.enable(gl.POLYGON_OFFSET_FILL); gl.polygonOffset(s.polygonOffset[0],s.polygonOffset[1]); } }\n" *
        "  function resetMaterialState(o){ if(!o.materialState) return; gl.depthFunc(gl.LEQUAL); gl.colorMask(true,true,true,true); gl.disable(gl.POLYGON_OFFSET_FILL); gl.polygonOffset(0,0); }\n" *
        "  function applyShadowSide(o){ const s=o.materialState; if(!(s&&s.shadowSide)) return applySide(o); const view=Object.create(o); view.side=s.shadowSide; applySide(view); }\n" *
        "  function shadowClipping(o,clip){ const s=o.materialState; return s&&s.clipShadows===false?clip:objectClipping(o,clip); }\n" *
        "  function draw(o,state,light,clip,fg,tm){",
    "linkedProgramInfo(p);\n    useProgram(p);\n" =>
        "linkedProgramInfo(p);\n    useProgram(p);\n    applyMaterialState(p,o);\n",
    "uniform1i(p,\"uClipCount\",objClip.count);" =>
        "uniform1i(p,\"uClipCount\",objClip.count); uniform1i(p,\"uClipIntersectFrom\",clipIntersectFrom(o,clip,objClip));",
    "gl.drawElements(mode,o.count,o.indexType,offset);\n    }\n  }\n  const nav=document" =>
        "gl.drawElements(mode,o.count,o.indexType,offset);\n    }\n    resetMaterialState(o);\n  }\n  const nav=document",
    "if(o.mode!==\"triangles\"||o.castShadow!==true) return; applySide(o);" =>
        "if(o.mode!==\"triangles\"||o.castShadow!==true) return; applyShadowSide(o);",
    "const objClip=objectClipping(o,clip||{count:0,planes:new Array(16).fill(0)}); uniform1i(p,\"uShadowClipCount\",objClip.count);" =>
        "const baseClip=clip||{count:0,planes:new Array(16).fill(0)}, objClip=shadowClipping(o,baseClip); uniform1i(p,\"uShadowClipCount\",objClip.count); uniform1i(p,\"uShadowClipIntersectFrom\",clipIntersectFrom(o,baseClip,objClip));",
    "bool shadowDepthClipped(vec3 p){ for(int i=0;i<MAX_SHADOW_CLIP;i++){ if(i>=uShadowClipCount) break; vec4 pl=uShadowClipPlane[i]; if(dot(pl.xyz,p)+pl.w<0.0) return true; } return false; }" =>
        "uniform int uShadowClipIntersectFrom; bool shadowDepthClipped(vec3 p){ bool inter=uShadowClipIntersectFrom<uShadowClipCount; for(int i=0;i<MAX_SHADOW_CLIP;i++){ if(i>=uShadowClipCount) break; vec4 pl=uShadowClipPlane[i]; bool outside=dot(pl.xyz,p)+pl.w<0.0; if(i<uShadowClipIntersectFrom){ if(outside) return true; } else if(!outside) inter=false; } return inter; }",
)

# Stencil state is fixed-function. Only the default framebuffer has a stencil
# attachment, so the shadow pass retains its own color and depth clears.
const _WEB_STENCIL_REWRITES = (
    "  const gl = canvas.getContext(\"webgl\", {antialias:true, preserveDrawingBuffer:true});" =>
        "  const gl = canvas.getContext(\"webgl\", {antialias:true, preserveDrawingBuffer:true, stencil:true});",
    "    if(gl.isContextLost()) throw contextLostError(\"capability check\");" =>
        "    if(gl.isContextLost()) throw contextLostError(\"capability check\");\n" *
        "    if(gl.getParameter(gl.STENCIL_BITS)!==8) throw new Error(\"the WebGL context requires an eight-bit stencil buffer for this export\");",
    "  function setLineWidth(w){" =>
        "  let stencilState=null;\n" *
        "  function applyStencilState(s){\n" *
        "    setCapability(gl.STENCIL_TEST,\"stencil\",!!s);\n" *
        "    if(!s||s===stencilState) return;\n" *
        "    const prev=stencilState;\n" *
        "    if(!prev||s.writeMask!==prev.writeMask) gl.stencilMask(s.writeMask);\n" *
        "    if(!prev||s.func!==prev.func||s.ref!==prev.ref||s.funcMask!==prev.funcMask) gl.stencilFunc(s.func,s.ref,s.funcMask);\n" *
        "    if(!prev||s.fail!==prev.fail||s.zFail!==prev.zFail||s.zPass!==prev.zPass) gl.stencilOp(s.fail,s.zFail,s.zPass);\n" *
        "    stencilState=s;\n" *
        "  }\n" *
        "  function setLineWidth(w){",
    "    gl.disable(gl.SCISSOR_TEST); gl.disable(gl.STENCIL_TEST); gl.disable(gl.POLYGON_OFFSET_FILL);" =>
        "    gl.disable(gl.SCISSOR_TEST); gl.disable(gl.STENCIL_TEST); gl.disable(gl.POLYGON_OFFSET_FILL);\n" *
        "    gl.stencilMask(0xff); gl.clearStencil(0); glCache.stencil=false; stencilState=null;",
    "    setDepthTest(o.depthTest!==false);\n" =>
        "    setDepthTest(o.depthTest!==false);\n    applyStencilState(o.materialState?.stencil);\n",
    "gl.enable(gl.SCISSOR_TEST); setDepthMask(true); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);" =>
        "gl.enable(gl.SCISSOR_TEST); setDepthMask(true); gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT|gl.STENCIL_BUFFER_BIT);",
    "if(!(viewScratch.length===1&&coversCanvas(viewScratch[0].viewport))) gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT);" =>
        "if(!(viewScratch.length===1&&coversCanvas(viewScratch[0].viewport))) gl.clear(gl.COLOR_BUFFER_BIT|gl.DEPTH_BUFFER_BIT|gl.STENCIL_BUFFER_BIT);",
)

# `_WEB_MATERIAL_FEATURE_REWRITES` with its replacement text adjusted for two
# optional features, so exports without them keep the group as it was:
# - `basic_specular`: MeshBasic's env term takes the specular map's red channel
#   as specularStrength (specularmap_fragment.glsl.js, envmap_fragment.glsl.js),
#   as the lit path's `classicEnv` already does;
# - `env_rotation`: the classic env ray is rotated by uEnvMapRotation before the
#   cube-map x mirror (envmap_fragment.glsl.js:39).
function _web_material_feature_variant(basic_specular::Bool, env_rotation::Bool)
    edits = Pair{String,String}[]
    basic_specular && push!(edits,
        "bc=classicEnvRay(bc,vClassicReflect,1.0);" =>
            "bc=classicEnvRay(bc,vClassicReflect,uUseSpecularColorMap>0.5?colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace).r:1.0);")
    env_rotation && push!(edits,
        "vec3 e=envColor(vec3(-d.x,d.y,d.z),0.0);" =>
            "vec3 rd=uEnvMapRotation*d; vec3 e=envColor(vec3(-rd.x,rd.y,rd.z),0.0);")
    for edit in edits
        hits = count(r -> last(r) isa AbstractString && occursin(first(edit), last(r)),
                     _WEB_MATERIAL_FEATURE_REWRITES)
        hits == 1 || error("viewer material-feature edit matches $hits rewrites: $(first(edit))")
    end
    return map(_WEB_MATERIAL_FEATURE_REWRITES) do rewrite
        replacement = last(rewrite)
        replacement isa AbstractString || return rewrite
        return first(rewrite) => foldl(replace, edits; init=replacement)
    end
end

const _WEB_MATERIAL_FEATURE_REWRITES_BASIC_SPECULAR = _web_material_feature_variant(true, false)
const _WEB_MATERIAL_FEATURE_REWRITES_ENV_ROTATION = _web_material_feature_variant(false, true)
const _WEB_MATERIAL_FEATURE_REWRITES_BASIC_SPECULAR_ENV_ROTATION = _web_material_feature_variant(true, true)

_web_material_feature_rewrites(basic_specular::Bool, env_rotation::Bool) =
    basic_specular ?
        (env_rotation ? _WEB_MATERIAL_FEATURE_REWRITES_BASIC_SPECULAR_ENV_ROTATION :
                        _WEB_MATERIAL_FEATURE_REWRITES_BASIC_SPECULAR) :
        (env_rotation ? _WEB_MATERIAL_FEATURE_REWRITES_ENV_ROTATION :
                        _WEB_MATERIAL_FEATURE_REWRITES)

# Environment-map rotation (three.js envMapRotation), for exports with a
# material that has an environment map and a non-zero rotation. Every env
# lookup direction is multiplied by the uploaded matrix (envmap_fragment.glsl.js:39,
# envmap_physical_pars_fragment.glsl.js getIBLIrradiance/getIBLRadiance); the
# classic ray's rotation is in `_web_material_feature_variant`. The transmission
# stand-in `behind` is not an env lookup in three.js (it samples the
# transmission render target), so it stays unrotated.
const _WEB_ENV_MAP_ROTATION_REWRITES = (
    "  vec3 envColor(vec3 dir,float rough){ if(" =>
        "  uniform mat3 uEnvMapRotation;\n  vec3 envColor(vec3 dir,float rough){ if(",
    "uUseEnvMap*envColor(normalize(mix(reflect(-v,n),n," =>
        "uUseEnvMap*envColor(uEnvMapRotation*normalize(mix(reflect(-v,n),n,",
    "uUseEnvMap*PI_*envColor(n,1.0)" =>
        "uUseEnvMap*PI_*envColor(uEnvMapRotation*n,1.0)",
    "uUseEnvMap*envColor(normalize(mix(reflect(-v,clearcoatN),clearcoatN," =>
        "uUseEnvMap*envColor(uEnvMapRotation*normalize(mix(reflect(-v,clearcoatN),clearcoatN,",
    "uniform1f(p,\"uLightMapIntensity\",o.lightMapIntensity==null?1:o.lightMapIntensity);" =>
        "uniform1f(p,\"uLightMapIntensity\",o.lightMapIntensity==null?1:o.lightMapIntensity); uniformMat3(p,\"uEnvMapRotation\",o.envMapRotation||IDENTITY3);",
)

# The column-major matrix the viewer multiplies env lookup directions by, or
# `nothing` when the material samples its environment map unrotated.
function _web_material_env_map_rotation(mat)
    mat isa AbstractMaterial && hasfield(typeof(mat), :env_map_rotation) || return nothing
    _envmap_field(mat) === nothing && return nothing
    rotation = mat.env_map_rotation
    _check_stored_env_map_rotation(rotation)
    _env_map_rotation_active(rotation) || return nothing
    return _env_map_rotation_matrix(rotation)
end

# MeshPhong's specular map scales the highlight by its red channel alone
# (specularmap_fragment.glsl.js; lights_phong_pars_fragment.glsl.js:20), as the
# CPU renderers do (`_phong_mapped_specular`). A specular map packed with the
# glossiness map (KHR_materials_pbrSpecularGlossiness, `glossinessPacked`)
# keeps its RGB specular colour. Spliced only for exports with such a
# MeshPhong, so every other export keeps its page.
const _WEB_PHONG_SPECULAR_STRENGTH_REWRITES = (
    "vec3 specColor=uSpecularColor*mix(vec3(1.0),colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace).rgb,uUseSpecularColorMap);" =>
        "vec4 specularTexel=colorTex(uSpecularColorMap,specularColorUv,uSpecularColorSpace); vec3 specColor=uSpecularColor*mix(vec3(1.0),uMaterialMode==7&&uUseGlossinessMap<0.5?specularTexel.rrr:specularTexel.rgb,uUseSpecularColorMap);",
)

_web_phong_specular_strength(mat) =
    mat isa MeshPhongMaterial && mat.specular_map isa Texture &&
    !_web_material_glossiness_packed(mat)

_web_basic_specular_env(mat) =
    mat isa MeshBasicMaterial && mat.specular_map isa Texture &&
    _web_material_env_combine(mat) != 0

# Whether any node of a scene, visible or not (including LOD levels), carries a
# material for which `predicate` holds. LOD level objects are already children.
function _web_node_any_material(predicate, node::AbstractObject3D)
    hasproperty(node, :material) && predicate(getproperty(node, :material)) && return true
    for child in get_children(node)
        _web_node_any_material(predicate, child) && return true
    end
    return false
end

# Whether a material needs `_WEB_MATERIAL_FEATURE_REWRITES`: exactly the
# materials for which `_web_write_drawable_json` writes a blend, premultiply,
# classic environment-map or alpha-hash field.
_web_material_uses_features(mat) =
    mat isa AbstractMaterial &&
    (!_web_blending_is_default(material_blending(mat)) ||
     _web_material_env_combine(mat) != 0 || _material_alpha_hash(mat) ||
     _material_bump_active(mat))

# Whether any node of an export case's scene, visible or not (including LOD
# levels), carries a material that uses one of those features. Derived
# drawables (wireframes, sprite proxies) keep their source material's blending,
# so the source material decides. The walk creates no objects, so object ids,
# and with them the exported data, stay as they were.
function _web_cases_have_material_features(cases::AbstractVector{WebGLExportCase})
    for case in cases
        _web_node_has_material_features(case.scene) && return true
    end
    return false
end

_web_node_has_material_features(node::AbstractObject3D) =
    _web_node_any_material(_web_material_uses_features, node)

# Viewer code for exports that use it, spliced in by `_web_write_webgl_html` as
# `_WEB_MATERIAL_FEATURE_REWRITES` is, so an export without the feature keeps the
# smaller page. `_web_cases_viewer_features` decides which groups an export needs.

# LightProbe lighting (order-1 coeffs and SH9), for exports with a LightProbe.
const _WEB_LIGHT_PROBE_REWRITES = (
    # Irradiance at the world normal: Diff3D's order-1 coeffs, clamped per
    # probe as render! does (the probes that cannot go negative sum unclamped in
    # uProbeCoeff; each other one has its slot in uProbeSigned), plus
    # three.js shGetIrradianceAt over the summed SH9 coefficients, unclamped
    # (lights_pars_begin.glsl.js, WebGLLights.js:283).
    "uniform vec3 uColor,uCamera,uAmbientColor,uEmissive,uFogColor;" =>
        "uniform vec3 uColor,uCamera,uAmbientColor,uProbeCoeff[4],uProbeSigned[4*MAX_PROBE],uProbeSH[9],uEmissive,uFogColor; uniform int uProbeCount; " *
        "vec3 probeIrradiance(vec3 n){ vec3 o1=uProbeCoeff[0]+uProbeCoeff[1]*n.x+uProbeCoeff[2]*n.y+uProbeCoeff[3]*n.z; " *
        "for(int i=0;i<MAX_PROBE;i++){ if(i>=uProbeCount) break; o1+=max(uProbeSigned[4*i]+uProbeSigned[4*i+1]*n.x+uProbeSigned[4*i+2]*n.y+uProbeSigned[4*i+3]*n.z,vec3(0.0)); } " *
        "return o1+uProbeSH[0]*0.886227+uProbeSH[1]*(2.0*0.511664*n.y)+uProbeSH[2]*(2.0*0.511664*n.z)+uProbeSH[3]*(2.0*0.511664*n.x)+uProbeSH[4]*(2.0*0.429043*n.x*n.y)+uProbeSH[5]*(2.0*0.429043*n.y*n.z)+uProbeSH[6]*(0.743125*n.z*n.z-0.247708)+uProbeSH[7]*(2.0*0.429043*n.x*n.z)+uProbeSH[8]*(0.429043*(n.x*n.x-n.y*n.y)); }",
    "vec3 irradiance=uAmbientColor+lightMapIrradiance;" =>
        "vec3 irradiance=uAmbientColor+lightMapIrradiance+probeIrradiance(n);",
    "const amb=[0,0,0], dirs=[], points=[], spots=[], hemis=[], rects=[], shadows=[];" =>
        "const amb=[0,0,0], probe=new Array(12).fill(0), probeSigned=new Array(12).fill(0), probeSH=new Array(27).fill(0), dirs=[], points=[], spots=[], hemis=[], rects=[], shadows=[]; let probeCount=0;",
    "const addShadow=(kind,index,l)=>{" =>
        "const addProbe=l=>{ if(!l.order1NonNegative&&probeCount>=MAX_PROBE) return; const k=l.intensity||0, order1=l.order1NonNegative?probe:probeSigned, off=l.order1NonNegative?0:12*probeCount++, coeffs=l.coeffs||[], sh=l.sh||[]; if(off>=order1.length) order1.push(0,0,0,0,0,0,0,0,0,0,0,0); for(let i=0;i<4;i++){ const c=coeffs[i]||ORIGIN3; for(let j=0;j<3;j++) order1[off+3*i+j]+=c[j]*k; } for(let i=0;i<sh.length&&i<9;i++) for(let j=0;j<3;j++) probeSH[3*i+j]+=sh[i][j]*k; }; const addShadow=(kind,index,l)=>{",
    "} else if(l.type===\"directional\" && dirs.length<MAX_DIR){" =>
        "} else if(l.type===\"lightProbe\"){ addProbe(l); } else if(l.type===\"directional\" && dirs.length<MAX_DIR){",
    "return {ambient:amb,dirCount:" =>
        "return {ambient:amb,probeCoeffs:probe.flat(),probeSigned:probeSigned,probeCount:probeCount,probeSH:probeSH,dirCount:",
    "uniform3v(p,\"uAmbientColor\",light.ambient);" =>
        "uniform3v(p,\"uAmbientColor\",light.ambient); uniform3v(p,\"uProbeCoeff[0]\",light.probeCoeffs); uniform3v(p,\"uProbeSigned[0]\",light.probeSigned); uniform1i(p,\"uProbeCount\",light.probeCount); uniform3v(p,\"uProbeSH[0]\",light.probeSH);",
)

# LightShadow intensity and normalBias, for exports with a shadow light whose
# shadow_intensity is not 1 or whose shadow_normal_bias is not 0.
const _WEB_SHADOW_SETTING_REWRITES = (
    "uShadowPointFar[MAX_SHADOW];" =>
        "uShadowPointFar[MAX_SHADOW],uShadowIntensity[MAX_SHADOW],uShadowNormalBias[MAX_SHADOW];",
    "  float shadowFor(int kind, int index, vec3 p){ float sh=1.0; if(uShadowCount>0&&uShadowKind[0]==kind&&uShadowLightIndex[0]==index) sh*=uShadowMode[0]==1?pointShadowSample0(p):shadowSample0(p); if(uShadowCount>1&&uShadowKind[1]==kind&&uShadowLightIndex[1]==index) sh*=uShadowMode[1]==1?pointShadowSample1(p):shadowSample1(p); return sh; }\n" =>
        "  // getShadow mixes the lit fraction toward 1 by the shadow intensity, and shadowmap_vertex\n" *
            "  // looks the map up at the world position moved along the normal by normalBias; Diff3D's\n" *
            "  // render! offsets along the shading normal (shadows.jl shadow_visibility), held in gShadowN.\n" *
            "  vec3 gShadowN;\n" *
            "  float shadowFor(int kind, int index, vec3 p){ float sh=1.0; if(uShadowCount>0&&uShadowKind[0]==kind&&uShadowLightIndex[0]==index){ vec3 q=p+gShadowN*uShadowNormalBias[0]; sh*=mix(1.0,uShadowMode[0]==1?pointShadowSample0(q):shadowSample0(q),uShadowIntensity[0]); } if(uShadowCount>1&&uShadowKind[1]==kind&&uShadowLightIndex[1]==index){ vec3 q=p+gShadowN*uShadowNormalBias[1]; sh*=mix(1.0,uShadowMode[1]==1?pointShadowSample1(q):shadowSample1(q),uShadowIntensity[1]); } return sh; }\n",
    "gCoatDirect=vec3(0.0); " =>
        "gCoatDirect=vec3(0.0); gShadowN=n; ",
    "pcfRadius:l.shadow.pcfRadius==null?0:l.shadow.pcfRadius,texel:" =>
        "pcfRadius:l.shadow.pcfRadius==null?0:l.shadow.pcfRadius,intensity:l.shadow.intensity==null?1:l.shadow.intensity,normalBias:l.shadow.normalBias||0,texel:",
    "pcfRadius:shadowValues(shadows,\"pcfRadius\",1),texel:" =>
        "pcfRadius:shadowValues(shadows,\"pcfRadius\",1),intensity:shadowValues(shadows,\"intensity\",1),normalBias:shadowValues(shadows,\"normalBias\",0),texel:",
    "    uniform1fv(p,\"uShadowTexel[0]\",su.texel);" =>
        "    uniform1fv(p,\"uShadowIntensity[0]\",su.intensity);\n" *
            "    uniform1fv(p,\"uShadowNormalBias[0]\",su.normalBias);\n" *
            "    uniform1fv(p,\"uShadowTexel[0]\",su.texel);",
)

# PerspectiveCamera view and film offsets and OrthographicCamera view offsets.
const _WEB_CAMERA_OFFSET_REWRITES = (
    "hy=(top-bottom)*.5*s; return M4.orthographic(" =>
        "hy=(top-bottom)*.5*s; if(cam.viewOffset) return viewOffsetOrthographic(cam.viewOffset,left,right,bottom,top,s,near,far); return M4.orthographic(",
    "zoomedFov=2*Math.atan(Math.tan(fov*.5)/camZoom);" =>
        "zoomedFov=2*Math.atan(Math.tan(fov*.5)/camZoom); if(cam&&(cam.viewOffset||cam.filmOffset)) return offAxisPerspective(M4.perspective(zoomedFov,aspect,near,far),cam,fov,aspect,camZoom,near);",
    "  function cameraViewState(cam,viewport){" =>
        "  // PerspectiveCamera.updateProjectionMatrix (PerspectiveCamera.js:366-393) with a view offset\n" *
            "  // or film offset, as Julia's projection_matrix builds it: the off-axis x/y terms of\n" *
            "  // Matrix4.makePerspective (Matrix4.js:1140-1184) on the symmetric projection's depth terms.\n" *
            "  function offAxisPerspective(proj,cam,fov,aspect,zoom,near){\n" *
            "    let top=near*Math.tan(fov*.5)/zoom, height=2*top, width=aspect*height, left=-.5*width; const v=cam.viewOffset;\n" *
            "    if(v){ left+=v[2]*width/v[0]; top-=v[3]*height/v[1]; width*=v[4]/v[0]; height*=v[5]/v[1]; }\n" *
            "    if(cam.filmOffset) left+=near*cam.filmOffset/(cam.filmGauge*Math.min(aspect,1));\n" *
            "    const right=left+width, bottom=top-height;\n" *
            "    proj[0]=2*near/(right-left); proj[5]=2*near/(top-bottom); proj[8]=(right+left)/(right-left); proj[9]=(top+bottom)/(top-bottom);\n" *
            "    return proj;\n" *
            "  }\n" *
            "  // OrthographicCamera.updateProjectionMatrix (OrthographicCamera.js:195-223) with a view\n" *
            "  // offset; `s` is the inverse zoom, including the orbit controls' zoom.\n" *
            "  function viewOffsetOrthographic(v,left,right,bottom,top,s,near,far){\n" *
            "    const sw=(right-left)/v[0]*s, sh=(top-bottom)/v[1]*s, cx=(right+left)*.5, cy=(top+bottom)*.5, l=cx-(right-left)*.5*s+sw*v[2], t=cy+(top-bottom)*.5*s-sh*v[3];\n" *
            "    return M4.orthographic(l,l+sw*v[4],t-sh*v[5],t,near,far);\n" *
            "  }\n" *
            "  function cameraViewState(cam,viewport){",
)

# EXT_sRGB uploads for sRGB colour textures.
const _WEB_SRGB_TEXTURE_REWRITES = (
    "  let maxTextureAnisotropy=" =>
        "  let srgbExt=gl.getExtension(\"EXT_sRGB\");\n" *
            "  let maxTextureAnisotropy=",
    "  function uploadTextureData(t,tex){\n" *
        "    if(!validTexturePayload(t)) throw new Error(\"Texture payload is invalid\");\n" =>
        "  // A colour texture in sRGB is stored as EXT_sRGB SRGB_ALPHA_EXT when the context has the\n" *
            "  // extension, so each texel is decoded before filtering, as three.js's SRGB8_ALPHA8 upload\n" *
            "  // (WebGLUtils.js convert, WebGLTextures.js getInternalFormat) and render!'s CPU decode do.\n" *
            "  // Without the extension an sRGB texture stays RGBA and is decoded in the shader after\n" *
            "  // filtering (colorTex). Data slots (normal, bump, roughness, ...) always read the raw upload.\n" *
            "  function srgbUpload(t){ return !!srgbExt&&!!t&&t.colorspace===\"srgb\"; }\n" *
            "  function srgbToLinear(x){ return x<0.04045?x*0.0773993808:Math.pow(x*0.9478672986+0.0521327014,2.4); }\n" *
            "  // EXT_sRGB cannot generateMipmap, so the mip chain of an sRGB texture is built here: each\n" *
            "  // level the 2x2 box average of the one above in linear light, as generateMipmap does for\n" *
            "  // three.js's SRGB8_ALPHA8 textures, re-encoded to sRGB bytes.\n" *
            "  let srgbMipDecode=null;\n" *
            "  function uploadSrgbMipmaps(t,target=gl.TEXTURE_2D,firstLevel=1){\n" *
            "    let w=t.width, h=t.height, level=0; const src=new Float32Array(w*h*4), d=t.data;\n" *
            "    if(t.colorspace===\"linear\"){ for(let i=0;i<src.length;i++) src[i]=d[i]/255; }\n" *
            "    else {\n" *
            "      if(!srgbMipDecode) srgbMipDecode=Float32Array.from({length:256},(_,i)=>srgbToLinear(i/255));\n" *
            "      for(let i=0;i<src.length;i+=4){ src[i]=srgbMipDecode[d[i]]; src[i+1]=srgbMipDecode[d[i+1]]; src[i+2]=srgbMipDecode[d[i+2]]; src[i+3]=d[i+3]/255; }\n" *
            "    }\n" *
            "    while(w>1||h>1){\n" *
            "      const nw=Math.max(1,w>>1), nh=Math.max(1,h>>1), sx=w>1?2:1, sy=h>1?2:1;\n" *
            "      const bytes=++level>=firstLevel?new Uint8Array(nw*nh*4):null;\n" *
            "      // Each output index is at or before the first source index it consumes,\n" *
            "      // and no later box reads those inputs, so every level reuses src.\n" *
            "      for(let y=0;y<nh;y++) for(let x=0;x<nw;x++) for(let c=0;c<4;c++){\n" *
            "        let sum=0; for(let dy=0;dy<sy;dy++) for(let dx=0;dx<sx;dx++) sum+=src[4*((sy*y+dy)*w+sx*x+dx)+c];\n" *
            "        const v=sum/(sx*sy), k=4*(y*nw+x)+c; src[k]=v;\n" *
            "        if(bytes) bytes[k]=Math.round(255*Math.min(1,Math.max(0,c===3?v:linearToSrgb(v))));\n" *
            "      }\n" *
            "      if(bytes) gl.texImage2D(target,level,srgbExt.SRGB_ALPHA_EXT,nw,nh,0,srgbExt.SRGB_ALPHA_EXT,gl.UNSIGNED_BYTE,bytes);\n" *
            "      w=nw; h=nh;\n" *
            "    }\n" *
            "  }\n" *
            "  function uploadTextureData(t,tex){\n" *
            "    if(!validTexturePayload(t)) throw new Error(\"Texture payload is invalid\");\n" *
            "    const srgb=tex===t.__webglSrgbTexture;\n",
    "    gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,t.width,t.height,0,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(t.data));" =>
        "    const format=srgb?srgbExt.SRGB_ALPHA_EXT:gl.RGBA;\n" *
            "    gl.texImage2D(gl.TEXTURE_2D,0,format,t.width,t.height,0,format,gl.UNSIGNED_BYTE,new Uint8Array(t.data));",
    "if(pot&&usesMipmaps(minFilter)){ if(t.mipmaps) uploadMipmaps(t,gl.RGBA,null); else gl.generateMipmap(gl.TEXTURE_2D); }" =>
        "if(pot&&usesMipmaps(minFilter)){ if(t.mipmaps) uploadMipmaps(t,format,srgb?srgbToLinear:null); else if(srgb) uploadSrgbMipmaps(t); else gl.generateMipmap(gl.TEXTURE_2D); }",
    "  const cubeTargets=" =>
        "  function makeColorTexture(t){\n" *
            "    if(!srgbUpload(t)) return makeTexture(t);\n" *
            "    if(t.__webglSrgbTexture) return t.__webglSrgbTexture;\n" *
            "    const tex=gl.createTexture();\n" *
            "    t.__webglSrgbTexture=tex;\n" *
            "    try{ uploadTextureData(t,tex); }catch(err){ delete t.__webglSrgbTexture; gl.deleteTexture(tex); throw err; }\n" *
            "    return tex;\n" *
            "  }\n" *
            "  const cubeTargets=",
    "    if(t.__webglTexture) uploadTextureData(t,t.__webglTexture);\n" =>
        "    if(t.__webglTexture) uploadTextureData(t,t.__webglTexture);\n" *
            "    if(t.__webglSrgbTexture) uploadTextureData(t,t.__webglSrgbTexture);\n",
    "    for(const e of (c.textures||[])) if(e&&e.texture) delete e.texture.__webglTexture;" =>
        "    for(const e of (c.textures||[])) if(e&&e.texture){ delete e.texture.__webglTexture; delete e.texture.__webglSrgbTexture; }",
    "for(const t of objectTextures(o)) delete t.__webglTexture; if(o.envTexture)" =>
        "for(const t of objectTextures(o)){ delete t.__webglTexture; delete t.__webglSrgbTexture; } if(o.envTexture)",
    "    maxTextureAnisotropy=anisotropyExt?" =>
        "    srgbExt=gl.getExtension(\"EXT_sRGB\");\n" *
            "    maxTextureAnisotropy=anisotropyExt?",
    "  function textureColorSpace(t){ return t&&t.colorspace===\"srgb\"?1:0; }" =>
        "  function textureColorSpace(t){ return t&&t.colorspace===\"srgb\"&&!srgbUpload(t)?1:0; }",
    "o.tex=makeTexture(o.texture);" =>
        "o.tex=makeColorTexture(o.texture);",
    "o.emissiveTex=makeTexture(o.emissiveTexture);" =>
        "o.emissiveTex=makeColorTexture(o.emissiveTexture);",
    "o.matcapTex=makeTexture(o.matcapTexture);" =>
        "o.matcapTex=makeColorTexture(o.matcapTexture);",
    "o.sheenColorTex=physicalTexturesEnabled?makeTexture(o.sheenColorTexture)" =>
        "o.sheenColorTex=physicalTexturesEnabled?makeColorTexture(o.sheenColorTexture)",
    "o.specularColorTex=physicalTexturesEnabled?makeTexture(o.specularColorTexture)" =>
        "o.specularColorTex=physicalTexturesEnabled?makeColorTexture(o.specularColorTexture)",
)

# Background cubes sample colors. Drawable environment maps continue to use
# CubeTexture's raw-data reflection semantics, and have their own upload cache.
const _WEB_SRGB_CUBE_REWRITES = (
    "  function makeCubeTexture(env){\n" =>
        "  let cubeLinearToSrgb=null;\n" *
        "  function cubeFaceBytes(data,encode){\n" *
        "    const bytes=new Uint8Array(data);\n" *
        "    if(encode){\n" *
        "      if(!cubeLinearToSrgb) cubeLinearToSrgb=Uint8Array.from({length:256},(_,i)=>Math.round(255*linearToSrgb(i/255)));\n" *
        "      for(let i=0;i<bytes.length;i+=4){ bytes[i]=cubeLinearToSrgb[bytes[i]]; bytes[i+1]=cubeLinearToSrgb[bytes[i+1]]; bytes[i+2]=cubeLinearToSrgb[bytes[i+2]]; }\n" *
        "    }\n" *
        "    return bytes;\n" *
        "  }\n" *
        "  function fillCubeMipTail(faces,nativeSrgb,mipCount){\n" *
        "    if(!nativeSrgb){ gl.generateMipmap(gl.TEXTURE_CUBE_MAP); return; }\n" *
        "    const first=faces[0];\n" *
        "    if(usesMipmaps(first.minFilter||first.filter)) for(let i=0;i<6;i++) uploadSrgbMipmaps(faces[i],cubeTargets[i],mipCount+1);\n" *
        "  }\n" *
        "  function makeCubeTexture(env,colors=false){\n",
    "    if(env.__webglCubeTexture) return env.__webglCubeTexture;" =>
        "    const srgb=colors&&env.faces.some(f=>f?.colorspace===\"srgb\");\n" *
        "    const cache=srgb?\"__webglSrgbCubeTexture\":\"__webglCubeTexture\";\n" *
        "    if(env[cache]) return env[cache];\n" *
        "    const nativeSrgb=srgb&&!!srgbExt, format=nativeSrgb?srgbExt.SRGB_ALPHA_EXT:gl.RGBA;",
    "      gl.texImage2D(cubeTargets[i],0,gl.RGBA,f.width,f.height,0,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(f.data));" =>
        "      gl.texImage2D(cubeTargets[i],0,format,f.width,f.height,0,format,gl.UNSIGNED_BYTE,cubeFaceBytes(f.data,srgb&&f.colorspace!==\"srgb\"));",
    "if(mipCount<Math.floor(Math.log2(first.width))) gl.generateMipmap(gl.TEXTURE_CUBE_MAP);" =>
        "if(mipCount<Math.floor(Math.log2(first.width))) fillCubeMipTail(env.faces,nativeSrgb,mipCount);",
    "            gl.texImage2D(cubeTargets[i],level,gl.RGBA,m.width,m.height,0,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(m.data));" =>
        "            gl.texImage2D(cubeTargets[i],level,format,m.width,m.height,0,format,gl.UNSIGNED_BYTE,cubeFaceBytes(m.data,srgb&&env.faces[i].colorspace!==\"srgb\"));",
    "if(pot&&!uploadedMipmaps) gl.generateMipmap(gl.TEXTURE_CUBE_MAP);" =>
        "if(pot&&!uploadedMipmaps) fillCubeMipTail(env.faces,nativeSrgb,0);",
    "    const maxLod=uploadedMipmaps?mipCount:(pot?Math.floor(Math.log2(first.width)):0);" =>
        "    const maxLod=uploadedMipmaps?mipCount:(pot&&(!nativeSrgb||usesMipmaps(minFilter))?Math.floor(Math.log2(first.width)):0);",
    "    env.__webglCubeTexture={texture:tex,maxLod:maxLod};\n    return env.__webglCubeTexture;" =>
        "    env[cache]={texture:tex,maxLod:maxLod,decodeSrgb:srgb&&!nativeSrgb};\n    return env[cache];",
)

# The DFG lookup table, for exports with a physically based ("lit") material.
const _WEB_DFG_LUT_REWRITES = (
    "  const meshFragmentShaderCubeLod=" =>
        "  // three.js r186 reads the split-sum DFG term from its 16x16 DFGLUTData texture\n" *
            "  // (WebGLRenderer.js dfgLUT, LinearFilter). With a 17th texture unit the mesh program samples\n" *
            "  // the same table, stored as 16-bit fixed point and filtered bilinearly in the shader with the\n" *
            "  // clamp-to-edge texel centres of LinearFilter; with 16 units DFGFit stands in.\n" *
            "  const DFG_LUT_RGBA=Uint8Array.from(atob(\"$(_WEB_DFG_LUT_BASE64)\"),c=>c.charCodeAt(0));\n" *
            "  const dfgLutTextureUnit=16;\n" *
            "  const dfgLutEnabled=physicalTexturesEnabled&&maxTextureUnits>dfgLutTextureUnit&&maxCombinedTextureUnits>dfgLutTextureUnit;\n" *
            "  function dfgLutShader(src){ return dfgLutEnabled?src.replace(\"vec2 DFG(float dotNV,float roughness){ return DFGFit(dotNV,roughness); }\",\"uniform sampler2D uDfgLut; vec2 dfgTexel(vec2 i){ vec4 t=texture2D(uDfgLut,(i+0.5)/16.0); return vec2(dot(t.rg,vec2(0.99610894941634,0.0038910505836576)),dot(t.ba,vec2(0.99610894941634,0.0038910505836576))); } vec2 DFG(float dotNV,float roughness){ vec2 x=clamp(vec2(roughness,dotNV)*16.0-0.5,0.0,15.0); vec2 i=min(floor(x),14.0); vec2 f=x-i; return mix(mix(dfgTexel(i),dfgTexel(i+vec2(1.0,0.0)),f.x),mix(dfgTexel(i+vec2(0.0,1.0)),dfgTexel(i+vec2(1.0)),f.x),f.y); }\"):src; }\n" *
            "  const meshFragmentShaderCubeLod=",
    "  const meshFragmentShaderRuntime=cubeTexturesEnabled?" =>
        "  const meshFragmentShaderRuntime=dfgLutShader(cubeTexturesEnabled?",
    "\"vec3 envColor(vec3 dir,float rough){ \");\n" =>
        "\"vec3 envColor(vec3 dir,float rough){ \"));\n",
    "  let defaultEnvCubeTex=null;\n" =>
        "  let defaultEnvCubeTex=null, dfgLutTex=null;\n" *
            "  function makeDfgLutTexture(){\n" *
            "    const tex=gl.createTexture();\n" *
            "    gl.bindTexture(gl.TEXTURE_2D,tex);\n" *
            "    gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);\n" *
            "    gl.texImage2D(gl.TEXTURE_2D,0,gl.RGBA,16,16,0,gl.RGBA,gl.UNSIGNED_BYTE,DFG_LUT_RGBA);\n" *
            "    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE);\n" *
            "    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE);\n" *
            "    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MIN_FILTER,gl.NEAREST);\n" *
            "    gl.texParameteri(gl.TEXTURE_2D,gl.TEXTURE_MAG_FILTER,gl.NEAREST);\n" *
            "    return tex;\n" *
            "  }\n",
    "    defaultEnvCubeTex=cubeTexturesEnabled?makeSolidCubeTexture():null;\n" =>
        "    defaultEnvCubeTex=cubeTexturesEnabled?makeSolidCubeTexture():null;\n" *
            "    dfgLutTex=dfgLutEnabled?makeDfgLutTexture():null;\n",
    "      if(o.specularColorTex) uniform1i(p,\"uSpecularColorMap\",11);\n" =>
        "      if(o.specularColorTex) uniform1i(p,\"uSpecularColorMap\",11);\n" *
            "      if(dfgLutEnabled) uniform1i(p,\"uDfgLut\",dfgLutTextureUnit);\n",
    "      bindShadowMaps(objShadows);\n" =>
        "      bindShadowMaps(objShadows);\n" *
            "      if(dfgLutEnabled) bindTextureUnit(dfgLutTextureUnit,gl.TEXTURE_2D,dfgLutTex);\n",
)

# three.js r186 normal-map tangent frames, for exports with a normal or clearcoat normal map
# on a mesh. Without a tangent attribute a front face takes getTangentFrame
# (normalmap_pars_fragment.glsl.js:16-37) on the world position, which the view rotation
# carries to three.js's view-space form: T and B share one scale, so the frame is neither
# orthogonal nor unit length. With tangents, the clearcoat normal map uses them only when a
# normal map is set too (USE_TANGENT, WebGLPrograms.js vertexTangents); otherwise tbn2 is
# getTangentFrame of the clearcoat UV. On a back face T and B are negated, by DOUBLE_SIDED
# (normal_fragment_begin.glsl.js:42-47, :63-68) or by a BackSide material's negated
# normalScale and clearcoatNormalScale (WebGLMaterials.js:186-198, :462-474): the cotangent
# frame's, and the tangent t, as the bitangent cross(n,t) has already turned with `n`.
const _WEB_NORMAL_MAP_REWRITES = (
    "  uniform float uFlatShading;\n" =>
        "  uniform float uFlatShading;\n" *
            "  mat3 tangentFrame(vec3 n, vec2 uv){ vec3 q0=dFdx(vWorld), q1=dFdy(vWorld); vec2 st0=dFdx(uv), st1=dFdy(uv); vec3 q1perp=cross(q1,n), q0perp=cross(n,q0); vec3 T=q1perp*st0.x+q0perp*st1.x; vec3 B=q1perp*st0.y+q0perp*st1.y; float det=max(dot(T,T),dot(B,B)); float scale=det==0.0?0.0:inversesqrt(det); return mat3(T*scale,B*scale,n); }\n",
    " vec3 q1=dFdx(vWorld), q2=dFdy(vWorld); vec2 st1=dFdx(uv), st2=dFdy(uv); vec3 s=normalize(q1*st2.t-q2*st1.t); vec3 t=normalize(-q1*st2.s+q2*st1.s); return normalize(mat3(s,t,n)*map); }" =>
        " mat3 f=tangentFrame(n,uv); if(!gl_FrontFacing){ f[0]=-f[0]; f[1]=-f[1]; } return normalize(f*map); }",
    "vec3 b=normalize(cross(n,t)*vTangent.w); return normalize(mat3(t,b,n)*map);" =>
        "vec3 b=normalize(cross(n,t)*vTangent.w); if(!gl_FrontFacing) t=-t; return normalize(mat3(t,b,n)*map);",
    "map.xy*=uClearcoatNormalScale; if(uUseTangents==1){" =>
        "map.xy*=uClearcoatNormalScale; if(uUseTangents==1&&uUseNormalMap>0.5){",
    # A flat-shaded material leaves the tangent attribute out (USE_TANGENT needs
    # flatShading false, WebGLProgram.js:567), so its maps take getTangentFrame.
    "uniform1i(p,\"uUseTangents\",o.hasTangents?1:0);" =>
        "uniform1i(p,\"uUseTangents\",o.hasTangents&&!(o.flatShading&&derivativesExt)?1:0);",
)

# Per-axis normal scales (three.js `normalScale` and `clearcoatNormalScale` are Vector2,
# `mapN.xy *= normalScale`, normal_fragment_maps.glsl.js), for exports with a scale whose
# components differ or a track that drives one component. A scale written as one number
# becomes a pair when such a track first sets one of its axes.
const _WEB_NORMAL_SCALE_XY_REWRITES = (
    "uEnvMapIntensity,uNormalScale,uClearcoatNormalScale," =>
        "uEnvMapIntensity; uniform vec2 uNormalScale,uClearcoatNormalScale; uniform float ",
    "uniform1f(p,\"uNormalScale\",o.normalScale==null?1:o.normalScale);" =>
        "uniform2v(p,\"uNormalScale\",scalePair(o.normalScale));",
    "uniform1f(p,\"uClearcoatNormalScale\",o.clearcoatNormalScale==null?1:o.clearcoatNormalScale);" =>
        "uniform2v(p,\"uClearcoatNormalScale\",scalePair(o.clearcoatNormalScale));",
    "  function cloneAnimValue(v){" =>
        "  function scalePair(v){ return Array.isArray(v)?v:(v==null?[1,1]:[v,v]); }\n  function cloneAnimValue(v){",
    "depthWrite:o.depthWrite,normalScale:o.normalScale," =>
        "depthWrite:o.depthWrite,normalScale:cloneAnimValue(o.normalScale),",
    "clearcoatNormalScale:o.clearcoatNormalScale," =>
        "clearcoatNormalScale:cloneAnimValue(o.clearcoatNormalScale),",
    "if(Array.isArray(o[prop])) assignComponent(o[prop],component,v);" =>
        "if(prop===\"normalScale\"||prop===\"clearcoatNormalScale\"){ if(component===0&&v.length===1){ o[prop]=v[0]; return true; } o[prop]=scalePair(o[prop]); } if(Array.isArray(o[prop])) assignComponent(o[prop],component,v);",
)

_web_per_axis_normal_scale(mat) =
    _web_material_normal_scale(mat) isa Vec2 || _web_material_clearcoat_normal_scale(mat) isa Vec2

# A track that sets one axis of a normal scale, or both axes separately.
_web_normal_scale_axis_track(tr::AbstractKeyframeTrack) =
    tr.property in (:normal_scale, :clearcoat_normal_scale) &&
    !(tr isa NumberKeyframeTrack && tr.component == 0)

# three.js r186 CineonToneMapping, ACESFilmicToneMapping, AgXToneMapping and
# NeutralToneMapping (tonemapping_pars_fragment.glsl.js), for exports whose cases use
# `tone_mapping=:cineon`, `:aces_filmic`, `:agx` or `:neutral` (modes 4-7). The viewer's
# four `toneMap` copies (mesh, line, point and sprite shaders) hand these modes to
# `threeToneMap` on the exposure-scaled colour, without the clamp of negative input the
# 2.0 modes apply, as three.js's toneMapping() does.
const _WEB_THREE_TONE_MAPPING_GLSL =
    "const mat3 ACESInputMat=mat3(vec3(0.59719,0.07600,0.02840),vec3(0.35458,0.90834,0.13383),vec3(0.04823,0.01566,0.83777)); " *
    "const mat3 ACESOutputMat=mat3(vec3(1.60475,-0.10208,-0.00327),vec3(-0.53108,1.10813,-0.07276),vec3(-0.07367,-0.00605,1.07602)); " *
    "const mat3 LINEAR_REC2020_TO_LINEAR_SRGB=mat3(vec3(1.6605,-0.1246,-0.0182),vec3(-0.5876,1.1329,-0.1006),vec3(-0.0728,-0.0083,1.1187)); " *
    "const mat3 LINEAR_SRGB_TO_LINEAR_REC2020=mat3(vec3(0.6274,0.0691,0.0164),vec3(0.3293,0.9195,0.0880),vec3(0.0433,0.0113,0.8956)); " *
    "const mat3 AgXInsetMatrix=mat3(vec3(0.856627153315983,0.137318972929847,0.11189821299995),vec3(0.0951212405381588,0.761241990602591,0.0767994186031903),vec3(0.0482516061458583,0.101439036467562,0.811302368396859)); " *
    "const mat3 AgXOutsetMatrix=mat3(vec3(1.1271005818144368,-0.1413297634984383,-0.14132976349843826),vec3(-0.11060664309660323,1.157823702216272,-0.11060664309660294),vec3(-0.016493938717834573,-0.016493938717834257,1.2519364065950405)); " *
    "vec3 RRTAndODTFit(vec3 v){ vec3 a=v*(v+0.0245786)-0.000090537; vec3 b=v*(0.983729*v+0.4329510)+0.238081; return a/b; } " *
    "vec3 agxDefaultContrastApprox(vec3 x){ vec3 x2=x*x; vec3 x4=x2*x2; return 15.5*x4*x2-40.14*x4*x+31.96*x4-6.868*x2*x+0.4298*x2+0.1191*x-0.00232; } " *
    "vec3 threeToneMap(vec3 color){ " *
    "if(uToneMapping==4){ color=max(vec3(0.0),color-0.004); return pow((color*(6.2*color+0.5))/(color*(6.2*color+1.7)+0.06),vec3(2.2)); } " *
    "if(uToneMapping==5){ color=ACESOutputMat*RRTAndODTFit(ACESInputMat*(color/0.6)); return clamp(color,0.0,1.0); } " *
    "if(uToneMapping==6){ color=AgXInsetMatrix*(LINEAR_SRGB_TO_LINEAR_REC2020*color); color=max(color,1e-10); color=log2(color); color=(color-(-12.47393))/(4.026069-(-12.47393)); color=clamp(color,0.0,1.0); color=agxDefaultContrastApprox(color); color=AgXOutsetMatrix*color; color=pow(max(vec3(0.0),color),vec3(2.2)); color=LINEAR_REC2020_TO_LINEAR_SRGB*color; return clamp(color,0.0,1.0); } " *
    "float x=min(color.r,min(color.g,color.b)); float offset=x<0.08?x-6.25*x*x:0.04; color-=offset; float peak=max(color.r,max(color.g,color.b)); if(peak<0.76) return color; float d=1.0-0.76; float newPeak=1.0-d*d/(peak+d-0.76); color*=newPeak/peak; float g=1.0-1.0/(0.15*(peak-newPeak)+1.0); return mix(color,vec3(newPeak),g); } "

const _WEB_THREE_TONE_MAPPING_REWRITES = (
    "vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c;" =>
        _WEB_THREE_TONE_MAPPING_GLSL *
            "vec3 toneMap(vec3 c){ if(uToneMapping>3) return threeToneMap(c*uToneExposure); c=max(c,vec3(0.0)); if(uToneMapping==0) return c;",
)

# `_WEB_MATERIAL_STATE_REWRITES` with the group above folded in, for exports that need both:
# the two rewrite the same head of toneMap, and `_web_write_rewritten` applies only one
# rewrite per anchor. A material with toneMapped = false skips every operator, as three.js
# compiles it with NoToneMapping.
const _WEB_MATERIAL_STATE_THREE_TONE_REWRITES = (
    first(_WEB_MATERIAL_STATE_REWRITES[1]) =>
        _WEB_THREE_TONE_MAPPING_GLSL *
            "uniform float uMatToneMapped,uMatFog,uMatDither; vec3 toneMap(vec3 c){ if(uToneMapping>3&&uMatToneMapped>0.5) return threeToneMap(c*uToneExposure); c=max(c,vec3(0.0)); if(uToneMapping==0||uMatToneMapped<0.5) return c;",
    Base.tail(_WEB_MATERIAL_STATE_REWRITES)...,
)

# alphaToCoverage (WebGLState.js:786-788), for exports with such a material: the
# material-state group with applyMaterialState and resetMaterialState extended,
# and two more edits. Exports without one keep the group, so their page is
# unchanged byte for byte.
const _WEB_ALPHA_TO_COVERAGE_STATE_EDITS = (
    "  function applyMaterialState(p,o){" =>
        "  // alphaToCoverage on the antialiased context; an opaque one keeps the canvas alpha,\n" *
        "  // as three.js's alpha-less drawing buffer does, while its fragment alpha (no OPAQUE\n" *
        "  // step, WebGLPrograms.js:264) drives the sample mask.\n" *
        "  function applyMaterialState(p,o){",
    "if(s.colorWrite===false) gl.colorMask(false,false,false,false); " =>
        "if(s.colorWrite===false) gl.colorMask(false,false,false,false); else if(s.alphaToCoverage&&!objectIsTransparent(o)) gl.colorMask(true,true,true,false); if(s.alphaToCoverage) gl.enable(gl.SAMPLE_ALPHA_TO_COVERAGE); ",
    "gl.polygonOffset(0,0); }\n" =>
        "gl.polygonOffset(0,0); gl.disable(gl.SAMPLE_ALPHA_TO_COVERAGE); }\n",
)

const _WEB_ALPHA_TO_COVERAGE_EXTRA_REWRITES = (
    # An opaque alphaToCoverage draw outputs its alpha (uOpaque 0), outside the material
    # record so that the next draw sharing the record rewrites uOpaque.
    "    bindObjectTextures(o,objShadows);\n    disableUnusedAttribs();" =>
        "    if(o.materialState&&o.materialState.alphaToCoverage&&!transparent){ uniform1f(p,\"uOpaque\",0,REQUIRED); info.materialRecord=null; }\n    bindObjectTextures(o,objShadows);\n    disableUnusedAttribs();",
    # The shadow pass approximates alphaToCoverage by alphaTest 0.5 at opacity 1
    # (WebGLShadowMap.js:493).
    "uniform1f(p,\"uShadowAlphaTest\",o.alphaTest||0); uniform1f(p,\"uShadowOpacity\",o.opacity==null?1:o.opacity);" =>
        "const shadowA2c=!!(o.materialState&&o.materialState.alphaToCoverage); uniform1f(p,\"uShadowAlphaTest\",shadowA2c?0.5:(o.alphaTest||0)); uniform1f(p,\"uShadowOpacity\",shadowA2c?1:(o.opacity==null?1:o.opacity));",
)

function _web_alpha_to_coverage_variant(group)
    for edit in _WEB_ALPHA_TO_COVERAGE_STATE_EDITS
        hits = count(r -> last(r) isa AbstractString && occursin(first(edit), last(r)), group)
        hits == 1 || error("viewer alphaToCoverage edit matches $hits rewrites: $(first(edit))")
    end
    edited = map(group) do rewrite
        replacement = last(rewrite)
        replacement isa AbstractString || return rewrite
        return first(rewrite) => foldl(replace, _WEB_ALPHA_TO_COVERAGE_STATE_EDITS; init=replacement)
    end
    return (edited..., _WEB_ALPHA_TO_COVERAGE_EXTRA_REWRITES...)
end

const _WEB_MATERIAL_STATE_A2C_REWRITES = _web_alpha_to_coverage_variant(_WEB_MATERIAL_STATE_REWRITES)
const _WEB_MATERIAL_STATE_THREE_TONE_A2C_REWRITES =
    _web_alpha_to_coverage_variant(_WEB_MATERIAL_STATE_THREE_TONE_REWRITES)

_web_material_slot_alpha_to_coverage(mats::AbstractVector) = any(_material_alpha_to_coverage, mats)
_web_material_slot_alpha_to_coverage(mat) = _material_alpha_to_coverage(mat)

# three.js InterpolateBezier keyframe tracks (BezierInterpolant.js), for exports
# with a :bezier track: the same arithmetic as Julia's _bezier_component, and
# like Interpolant.evaluate the first key itself is interpolated (s = 0).
const _WEB_BEZIER_TRACK_REWRITES = (
    "  // A glTF cubic-spline rotation is copied raw only before its first key:" =>
        "  // three.js BezierInterpolant (src/math/interpolants/BezierInterpolant.js), as Julia's\n" *
            "  // _bezier_component: per component the parameter s of the time curve through the out\n" *
            "  // tangent of key i and the in tangent of key i+1 (at most 8 clamped Newton steps), then the\n" *
            "  // value curve at s.\n" *
            "  function cubicBezier(s,p0,p1,p2,p3){ const k=1-s; return k*k*k*p0+3*k*k*s*p1+3*k*s*s*p2+s*s*s*p3; }\n" *
            "  function cubicBezierSlope(s,p0,p1,p2,p3){ const k=1-s; return 3*k*k*(p1-p0)+6*k*s*(p2-p1)+3*s*s*(p3-p2); }\n" *
            "  function solveBezierParameter(x,x0,x1,x2,x3){ let s=(x-x0)/(x3-x0); for(let n=0;n<8;n++){ const e=cubicBezier(s,x0,x1,x2,x3)-x; if(Math.abs(e)<1e-10) break; const m=cubicBezierSlope(s,x0,x1,x2,x3); if(Math.abs(m)<1e-10) break; s=Math.max(0,Math.min(1,s-e/m)); } return s; }\n" *
            "  function bezierSample(tr,stride,i,t){ const t0=tr.times[i], t1=tr.times[i+1], w=2*stride, r=new Array(stride); for(let c=0;c<stride;c++){ const o0=i*w+2*c, o1=(i+1)*w+2*c, s=solveBezierParameter(t,t0,tr.outTangents[o0],tr.inTangents[o1],t1); r[c]=cubicBezier(s,tr.values[i*stride+c],tr.outTangents[o0+1],tr.inTangents[o1+1],tr.values[(i+1)*stride+c]); } return r; }\n" *
            "  // A glTF cubic-spline rotation is copied raw only before its first key:",
    "(t===times[0]&&!(tr.kind===\"quat\"&&tr.interpolation===\"cubicspline\"))) return tr.values.slice(0,stride);" =>
        "(t===times[0]&&!(tr.kind===\"quat\"&&tr.interpolation===\"cubicspline\")&&tr.interpolation!==\"bezier\")) return tr.values.slice(0,stride);",
    "if(tr.interpolation===\"step\") return tr.values.slice(i*stride,i*stride+stride);" =>
        "if(tr.interpolation===\"step\") return tr.values.slice(i*stride,i*stride+stride); if(tr.interpolation===\"bezier\") return bezierSample(tr,stride,i,t);",
)

# On the frame where a clamped pingpong clip finishes, three.js mirrors the held
# time by the finishing step's loop count, the frames after it by the count from
# before the final wrap (AnimationAction.js:815-856; _animation_loop_time with
# `previous`). The player passes each case's previous frame time to clipTime;
# only pages with such a clip get it, so other pages keep their bytes.
const _WEB_PINGPONG_FINISH_REWRITES = (
    "  function clipTime(clip,t){ const d=clip.duration||0," =>
        "  function clipFinished(clip,t){ const d=clip.duration||0, x=t*(clip.timeScale==null?1:clip.timeScale), reps=clip.repetitions==null?-1:clip.repetitions; if(x===0||reps<0||!(d>0)||(x>=0&&x<d)) return false; const q=Math.floor(x/d), ld=Math.max(-9007199254740992,Math.min(9007199254740992,q)); return reps-((x>0?0:-1)+Math.abs(ld))<=0; }\n" *
        "  function clipTime(clip,t,prev){ const d=clip.duration||0,",
    "const kept=(x>0?Math.max(reps,1):reps)-1;" =>
        "const kept=prev!==undefined&&!clipFinished(clip,prev)?lc:(x>0?Math.max(reps,1):reps)-1;",
    "  function applyAnimations(c,t){ " => "  function applyAnimations(c,t){ const prevT=c.prevAnimTime; c.prevAnimTime=t; ",
    "const ct=clipTime(clip,t)," => "const ct=clipTime(clip,t,prevT),",
)

# ShaderMaterial, for exports that use one with GLSL sources: the viewer compiles the material's
# own program, with the prefix three.js gives it, and draws the mesh with it. Vertices are posed
# before they reach the shader, as the CPU renderers pose them before `program` runs.
const _WEB_SHADER_MATERIAL_REWRITES = (
    "  function uploadObjectGPU(o){\n" =>
        raw"""
          // ShaderMaterial (three.js WebGLProgram.js prefix): the material's GLSL after the uniforms and
          // attributes three.js declares for it. #extension lines move to the top, as GLSL requires, and
          // an opaque material writes alpha 1.
          const SHADER_PRECISION="#ifdef GL_FRAGMENT_PRECISION_HIGH\nprecision highp float; precision highp int;\n#else\nprecision mediump float; precision mediump int;\n#endif\n";
          function shaderStage(source,prefix,wrap){ const ext=[]; const body=source.replace(/^[ \t]*#extension[^\n]*$/gm,m=>{ ext.push(m.trim()); return ""; }); if(wrap!==null&&/\b(dFdx|dFdy|fwidth)\b/.test(body)&&!ext.some(e=>e.includes("GL_OES_standard_derivatives"))) ext.push("#extension GL_OES_standard_derivatives : enable"); return ext.map(e=>e+"\n").join("")+prefix+(wrap?"#define main shaderMain\n"+body+"\n#undef main\nvoid main(){ shaderMain(); gl_FragColor.a=1.0; }\n":body); }
          const shaderPrograms=new Map();
          function uploadShader(o){
            const vs=shaderStage(o.shader.vertex,"precision highp float; precision highp int;\nuniform mat4 modelMatrix,modelViewMatrix,projectionMatrix,viewMatrix; uniform mat3 normalMatrix; uniform vec3 cameraPosition; uniform bool isOrthographic;\nattribute vec3 position; attribute vec3 normal; attribute vec2 uv;\n",null), fs=shaderStage(o.shader.fragment,SHADER_PRECISION+"uniform mat4 viewMatrix; uniform vec3 cameraPosition; uniform bool isOrthographic;\n",!objectIsTransparent(o)), key=vs+"\u0000"+fs;
            if(!shaderPrograms.has(key)) shaderPrograms.set(key,program(vs,fs,"position")); o.shaderProgram=shaderPrograms.get(key);
            o.shaderBuffers=o.shader.attributes.map(a=>({name:a.name,size:a.size,buf:buf(a.data)})); let unit=0;
            o.shaderTextures=o.shader.uniforms.filter(u=>u.texture).map(u=>({name:u.name,unit:unit++,tex:makeTexture(u.texture)}));
            if(unit>maxTextureUnits) throw new Error("a ShaderMaterial uses "+unit+" textures; this device has "+maxTextureUnits+" texture units"); }
          const SHADER_UNIFORM_KINDS=[UNIFORM_FLOAT,UNIFORM_INT,UNIFORM_VEC2,UNIFORM_VEC3,UNIFORM_VEC4,UNIFORM_MAT3,UNIFORM_MAT4,
            {label:"ivec2",width:2,integer:true,types:[gl.INT_VEC2],many:(l,v)=>gl.uniform2iv(l,v)},
            {label:"ivec3",width:3,integer:true,types:[gl.INT_VEC3],many:(l,v)=>gl.uniform3iv(l,v)},
            {label:"ivec4",width:4,integer:true,types:[gl.INT_VEC4],many:(l,v)=>gl.uniform4iv(l,v)},
            {label:"mat2",width:4,integer:false,types:[gl.FLOAT_MAT2],many:(l,v)=>gl.uniformMatrix2fv(l,false,v)}];
          function writeShaderUniform(p,name,value){ const entry=uniformEntry(p,name); if(!entry) return; const kind=entry.kind||SHADER_UNIFORM_KINDS.find(k=>k.types.includes(entry.type)); if(!kind) throw new Error("ShaderMaterial uniform "+name+" has an unsupported GLSL type"); writeUniform(p,name,kind,value.length===1&&kind.one?value[0]:value); }
          const shaderNormalScratch=new Array(9);
          function drawShader(o,state){ const p=o.shaderProgram; useProgram(p); initAttribs();
            attrib(p,"position",o.posBuf); attrib(p,"normal",o.nrmBuf); attrib(p,"uv",o.uvBuf,2); for(const a of o.shaderBuffers) attrib(p,a.name,a.buf,a.size);
            // Missing arrays read the generic attribute at that location, which another
            // program may have changed. ShaderMaterial.defaultAttributeValues uses white
            // for color, zero for the texture coordinates.
            for(const [name,a] of linkedProgramInfo(p).attributes) if(!newAttribs[a.location]){
              const v=name==="color"?1:0; genericAttrib3(a.location,v,v,v);
            }
            gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,o.idxBuf); disableUnusedAttribs();
            writeShaderUniform(p,"viewMatrix",state.view); writeShaderUniform(p,"projectionMatrix",state.proj); writeShaderUniform(p,"cameraPosition",state.eye); writeShaderUniform(p,"isOrthographic",[currentDrawCamera&&currentDrawCamera.type==="orthographic"?1:0]);
            for(const u of o.shader.uniforms) if(!u.texture) writeShaderUniform(p,u.name,u.value);
            for(const t of o.shaderTextures){ bindTextureUnit(t.unit,gl.TEXTURE_2D,t.tex); writeShaderUniform(p,t.name,[t.unit]); }
            for(const im of (o.instanceMatrices||[null])){ const model=im?M4.mul(o.matrix,im):o.matrix, view=M4.mul(state.view,model); writeShaderUniform(p,"modelMatrix",model); writeShaderUniform(p,"modelViewMatrix",view); writeShaderUniform(p,"normalMatrix",M4.normal3(view,shaderNormalScratch)); gl.drawElements(gl.TRIANGLES,o.count,o.indexType,drawOffset(o)); } }
          function uploadObjectGPU(o){
        """,
    # A context can be lost partway through a rebuild, before glRebuildCount
    # advances. A program from that attempt belongs to the lost context too.
    "    for(const c of DATA.cases) resetTextureUploads(c);" =>
        "    shaderPrograms.clear();\n    for(const c of DATA.cases) resetTextureUploads(c);",
    "    o.instanceBuf=instMats?buf(instMats.flat()):null;" =>
        "    if(o.shader) uploadShader(o);\n    o.instanceBuf=instMats?buf(instMats.flat()):null;",
    # A custom program can declare its own aPosition alongside the built-in position.
    "  function program(vs,fs){" =>
        "  function program(vs,fs,positionName=\"aPosition\"){",
    "    gl.bindAttribLocation(p,0,\"aPosition\");" =>
        "    gl.bindAttribLocation(p,0,positionName);",
    "    const p=drawProgram(o), info=linkedProgramInfo(p);" =>
        "    if(o.shader){ drawShader(o,state); return; }\n    const p=drawProgram(o), info=linkedProgramInfo(p);",
    "  function drawProgram(o){ return " =>
        "  function drawProgram(o){ return o.shader?o.shaderProgram:",
    "  function objectTextures(o){ return textureFields.map(f=>o[f]).filter(t=>t); }" =>
        "  function objectTextures(o){ return textureFields.map(f=>o[f]).concat(o.shader?o.shader.uniforms.map(u=>u.texture):[]).filter(t=>t); }",
    "  function resolveTextureRefs(c){ const table=new Map(); for(const e of (c.textures||[])) if(e&&e.id!=null) table.set(e.id,e.texture||null);" =>
        "  function resolveTextureRefs(c){ const table=new Map(); for(const e of (c.textures||[])) if(e&&e.id!=null) table.set(e.id,e.texture||null); for(const o of (c.objects||[])) if(o.shader) for(const u of o.shader.uniforms) if(u.texture&&u.texture.ref!=null) u.texture=table.get(u.texture.ref)||null;",
    "    o.skinDirty=!!(o.skin&&o.skin.bones&&o.skin.bones.length&&!(o.shaderSkin||o.textureSkin));" =>
        "    if(o.shader) o.shaderSkin=o.textureSkin=false;\n    o.skinDirty=!!(o.skin&&o.skin.bones&&o.skin.bones.length&&!(o.shaderSkin||o.textureSkin));",
)

# Attributes the viewer always declares; a shader's other attributes come from the geometry.
const _WEB_SHADER_BUILTIN_ATTRIBUTES = ("position", "normal", "uv")
const _WEB_SHADER_ATTRIBUTE =
    r"\battribute\s+(?:(?:lowp|mediump|highp)\s+)?(?:float|vec[234])\s+([A-Za-z_]\w*(?:\s*,\s*[A-Za-z_]\w*)*)"

# Ignore commented declarations and preprocessor directives. Preserve whitespace
# between tokens, including a newline when a block comment spans lines.
_web_shader_code(source) = replace(source, r"//[^\n\r]*|/\*.*?\*/"s =>
    comment -> occursin('\n', comment) ? "\n" : " ")

function _web_validate_shader_material(mat::ShaderMaterial, mode, wireframe::Bool)
    (isempty(strip(mat.vertex_shader)) || isempty(strip(mat.fragment_shader))) &&
        throw(ArgumentError("WebGL export does not support ShaderMaterial without both GLSL sources (vertex_shader and fragment_shader); its Julia `program` runs only in the CPU renderers"))
    (mode == "triangles" && !wireframe) ||
        throw(ArgumentError("WebGL export draws a ShaderMaterial only on meshes"))
    for (name, source) in (("vertex_shader", mat.vertex_shader), ("fragment_shader", mat.fragment_shader))
        source = _web_shader_code(source)
        occursin(r"^[ \t]*#include\b"m, source) &&
            throw(ArgumentError("WebGL export cannot resolve three.js #include chunks in the $name of a ShaderMaterial"))
        occursin(r"^[ \t]*#version\b"m, source) &&
            throw(ArgumentError("WebGL export needs GLSL ES 1.00 in the $name of a ShaderMaterial, without a #version line"))
    end
    return nothing
end

# A uniform's value, or the `value` of a three.js `{ value: ... }` entry.
_web_shader_uniform(v) = v
_web_shader_uniform(v::AbstractDict) =
    haskey(v, "value") ? v["value"] : haskey(v, :value) ? v[:value] : v
_web_shader_uniform(v::NamedTuple) = haskey(v, :value) ? v.value : v

# Flatten array uniforms in a single growing buffer. Repeated concatenation
# copied the entire prefix for every scalar, vector or matrix in an array.
_web_shader_numbers(name, v) = _web_shader_numbers!(Float64[], name, v)
_web_shader_numbers!(a, name, v::Real) = push!(a, v)
_web_shader_numbers!(a, name, v::Vec2) = push!(a, v.x, v.y)
_web_shader_numbers!(a, name, v::Vec3) = push!(a, v.x, v.y, v.z)
_web_shader_numbers!(a, name, v::Union{Vec4,Quaternion}) = push!(a, v.x, v.y, v.z, v.w)
_web_shader_numbers!(a, name, v::Color3) = push!(a, v.r, v.g, v.b)
_web_shader_numbers!(a, name, v::Union{Mat3,Mat4}) = append!(a, v.e)
function _web_shader_numbers!(a, name, v::Union{AbstractVector,Tuple})
    isempty(v) && _web_shader_uniform_error(name, v)
    for x in v
        _web_shader_numbers!(a, name, x)
    end
    return a
end
_web_shader_numbers!(a, name, v) = _web_shader_uniform_error(name, v)
@noinline _web_shader_uniform_error(name, v) = throw(ArgumentError(
    "WebGL export cannot write the ShaderMaterial uniform $name of type $(typeof(v))"))

_web_shader_uniform_textures(mat::ShaderMaterial) =
    Texture[v for v in (_web_shader_uniform(mat.uniforms[k]) for k in sort!(collect(keys(mat.uniforms))))
            if v isa Texture]

function _web_write_shader_json(io::IO, mat::ShaderMaterial, geo::BufferGeometry,
                                num_buf::Vector{UInt8}, texture_registry)
    write(io, ",\"shader\":{\"vertex\":")
    _js_write_str(io, mat.vertex_shader)
    write(io, ",\"fragment\":")
    _js_write_str(io, mat.fragment_shader)
    write(io, ",\"uniforms\":[")
    for (i, name) in enumerate(sort!(collect(keys(mat.uniforms))))
        i == 1 || write(io, ',')
        value = _web_shader_uniform(mat.uniforms[name])
        write(io, "{\"name\":")
        _js_write_str(io, name)
        if value isa Texture
            write(io, ",\"texture\":")
            _web_write_texture_or_ref_json(io, value, num_buf, texture_registry)
        else
            write(io, ",\"value\":")
            _js_write_array(io, _web_shader_numbers(name, value), num_buf)
        end
        write(io, '}')
    end
    write(io, "],\"attributes\":[")
    code = _web_shader_code(mat.vertex_shader)
    names = unique(String(strip(name)) for m in eachmatch(_WEB_SHADER_ATTRIBUTE, code)
                   for name in split(m.captures[1], ','))
    first = true
    for name in names
        name in _WEB_SHADER_BUILTIN_ATTRIBUTES && throw(ArgumentError(
            "the vertex_shader of a ShaderMaterial must not declare `$name`, which is declared for it"))
        # As in three.js, an attribute the geometry lacks reads its default value; uv1 is the
        # second texture coordinate set.
        key = name == "uv1" ? :uv2 : Symbol(name)
        has_attribute(geo, key) || continue
        attribute = get_attribute(geo, key)
        1 <= attribute.item_size <= 4 || throw(ArgumentError(
            "the attribute $name has $(attribute.item_size) components; a shader attribute holds 1 to 4"))
        length(attribute.data) == attribute.item_size * geo.n_vertices || throw(ArgumentError(
            "the attribute $name does not cover the geometry's $(geo.n_vertices) vertices"))
        first ? (first = false) : write(io, ',')
        write(io, "{\"name\":")
        _js_write_str(io, name)
        write(io, ",\"size\":")
        _web_print_int(io, attribute.item_size)
        write(io, ",\"data\":")
        _js_write_array(io, attribute.data, num_buf)
        write(io, '}')
    end
    write(io, "]}")
    return nothing
end

# Displacement maps on skinned or morphed meshes: such a mesh is posed on the CPU and displaced
# last, so its colour and shadow passes draw the same vertices.
const _WEB_POSED_DISPLACEMENT_REWRITES = (
    "  function updateMorph(o){" =>
        "  // displacementmap_vertex.glsl.js on posed vertices: along the posed unit normal.\n  function displaceVertices(p,n,d){ for(let i=0;i<d.length;i++){ const x=n[3*i],y=n[3*i+1],z=n[3*i+2],l2=x*x+y*y+z*z; if(!(l2>0)) continue; const k=d[i]/Math.sqrt(l2); p[3*i]+=x*k; p[3*i+1]+=y*k; p[3*i+2]+=z*k; } }\n  function updateMorph(o){",
    "normalizeTriples(n,3); if(tan) normalizeTriples(tan,4); o.morphedPositions=p;" =>
        "normalizeTriples(n,3); if(tan) normalizeTriples(tan,4); if(o.displacement&&!o.skin) displaceVertices(p,n,o.displacement); o.morphedPositions=p;",
    "o.positions=p; o.normals=n; sc.p32.set(p);" =>
        "if(o.displacement) displaceVertices(p,n,o.displacement); o.positions=p; o.normals=n; sc.p32.set(p);",
    "o.skin.bones.length<=MAX_BONES&&!o.hasMorphTargets);" =>
        "o.skin.bones.length<=MAX_BONES&&!o.hasMorphTargets&&!o.displacement);",
    "boneTexturesEnabled&&!o.hasMorphTargets);" =>
        "boneTexturesEnabled&&!o.hasMorphTargets&&!o.displacement);",
)

_web_posed_displacement(obj) =
    obj isa SkinnedMesh || (hasproperty(obj, :morph_target_influences) &&
                            !isempty(getproperty(obj, :morph_target_influences)))

# Additive clips, for exports with one (`AnimationClip` `blend_mode=:additive`). The player
# plays them at weight 1, as `AnimationActionMixer` does for a playing action.
const _WEB_ADDITIVE_CLIP_REWRITES = (
    "for(const clip of c.animations){ " =>
        "for(const clip of orderedClips(c)){ const additive=clip.blendMode===\"additive\"; ",
    "if(k>0) o.morphWeights[k-1]=v[0]; else if(tr.morphComponents) continue; else o.morphWeights=v.slice();" =>
        "if(additive){ if(k>0) o.morphWeights[k-1]=(o.morphWeights[k-1]||0)+v[0]; else if(!tr.morphComponents) o.morphWeights=v.map((x,i)=>(o.morphWeights[i]||0)+x); o.morphDirty=true; continue; } if(k>0) o.morphWeights[k-1]=v[0]; else if(tr.morphComponents) continue; else o.morphWeights=v.slice();",
    "for(const l of lights) setLightAnim(l,tr.property,v,tr.component||0); for(const cam of (cameraById.get(tr.target)||[])) setCameraAnim(cam,tr.property,v,tr.component||0); const objs=objectById.get(tr.target)||[]; for(const o of objs) if(!setRenderableAnim(o,tr.property,v,tr.component||0)) setNodeAnim(o,tr.property,v,tr.component||0); for(const n of (nodeById.get(tr.target)||[])) setNodeAnim(n,tr.property,v,tr.component||0);" =>
        "if(additive){ addAnim(tr,v,lights,c.animationTargets); continue; } for(const l of lights) setLightAnim(l,tr.property,v,tr.component||0); for(const cam of (cameraById.get(tr.target)||[])) setCameraAnim(cam,tr.property,v,tr.component||0); const objs=objectById.get(tr.target)||[]; for(const o of objs) if(!setRenderableAnim(o,tr.property,v,tr.component||0)) setNodeAnim(o,tr.property,v,tr.component||0); for(const n of (nodeById.get(tr.target)||[])) setNodeAnim(n,tr.property,v,tr.component||0);",
    "  function setNodeAnim(n,prop,v,component=0){" =>
        raw"""
          // Additive clips (AdditiveAnimationBlendMode) play after the normal ones and add their values
          // to what the target holds (PropertyMixer _lerpAdditive, _slerpAdditive at weight 1); a Bool
          // track sets its value. A texture several drawables share takes a track's offset once.
          function quatMul(a,b){ return [a[0]*b[3]+a[3]*b[0]+a[1]*b[2]-a[2]*b[1],a[1]*b[3]+a[3]*b[1]+a[2]*b[0]-a[0]*b[2],a[2]*b[3]+a[3]*b[2]+a[0]*b[1]-a[1]*b[0],a[3]*b[3]-a[0]*b[0]-a[1]*b[1]-a[2]*b[2]]; }
          function orderedClips(c){ return c.orderedClips||(c.orderedClips=c.animations.filter(k=>k.blendMode!=="additive").concat(c.animations.filter(k=>k.blendMode==="additive"))); }
          function offsetAnim(cur,tr,v){ if(cur==null||typeof cur==="boolean") return v; if(tr.kind==="quat") return quatMul(cur,v); const k=tr.component||0; if(k===0&&(tr.property==="normalScale"||tr.property==="clearcoatNormalScale")){ const x=Array.isArray(cur)?cur[0]:cur, y=Array.isArray(cur)?cur[1]:cur; return [x+v[0],y+(v.length>1?v[1]:v[0])]; } if(k>0) return [(Array.isArray(cur)?cur[k-1]:cur)+v[0]]; return Array.isArray(cur)?v.map((x,i)=>(cur[i]||0)+x):[cur+v[0]]; }
          function cameraAnimValue(cam,prop){ return prop==="target"?cam.localTarget:(prop==="up"?cam.localUp:cam[prop]); }
          function nodeAnimValue(n,prop){ return prop==="position"?n.animPos:(prop==="scale"?n.animScale:(prop==="quaternion"?n.animQuat:(prop==="rotation"?n.animEuler:null))); }
          function addAnim(tr,v,lights,{cameraById,objectById,nodeById}){ const prop=tr.property, k=tr.component||0, textures=new Set(); for(const l of lights) setLightAnim(l,prop,offsetAnim(l[prop],tr,v),k); for(const cam of (cameraById.get(tr.target)||[])) setCameraAnim(cam,prop,offsetAnim(cameraAnimValue(cam,prop),tr,v),k); for(const o of (objectById.get(tr.target)||[])){ const hit=textureAnimTarget(o,prop); if(hit&&hit[0]){ if(textures.has(hit[0])) continue; textures.add(hit[0]); } const cur=hit?(hit[0]&&hit[1]!=="matrix_auto_update"?hit[0][hit[1]]:null):o[prop]; if(!setRenderableAnim(o,prop,offsetAnim(cur,tr,v),k)) setNodeAnim(o,prop,offsetAnim(nodeAnimValue(o,prop),tr,v),k); } for(const n of (nodeById.get(tr.target)||[])) setNodeAnim(n,prop,offsetAnim(nodeAnimValue(n,prop),tr,v),k); }
        """ * "  function setNodeAnim(n,prop,v,component=0){",
)

# A zero-length clip with finite repetitions finishes on its first frame
# (AnimationAction._updateTime; _animation_loop_time): disabled, or held at time
# 0 when clamped.
const _WEB_ZERO_LENGTH_CLIP_REWRITES = (
    "if(d<=0) return 0; let time=x" => "if(d<=0) return reps>=0&&!clamp?null:0; let time=x",
)

# ShadowMaterial (shadow.glsl.js), for exports that use it: material mode 8
# draws `color` with alpha `opacity * (1 - getShadowMask())`, the mask being the
# product of the object's shadow lookups (shadowmask_pars_fragment.glsl.js), after
# tone mapping, output encoding and fog as the other modes. shadow.glsl.js has no
# clipping chunk, so the mode skips the clip test. With the shadow-setting group,
# the normal-bias offset takes the interpolated normal, as render! does.
function _web_shadow_material_rewrites(shadow_settings::Bool)
    normal = shadow_settings ?
        "vec3 shadowN=safeNormal(vNormal); if(!gl_FrontFacing) shadowN=-shadowN; gShadowN=shadowN; " : ""
    return (
        "void main(){ if(clipped(vWorld)) discard; vec2 uv=" =>
            "void main(){ if(uMaterialMode!=8&&clipped(vWorld)) discard; vec2 uv=",
        "float viewDistance=max(-vViewZ,0.0); if(uMaterialMode==1){" =>
            "float viewDistance=max(-vViewZ,0.0); if(uMaterialMode==8){ " * normal *
            "float shadowMask=1.0; if(uShadowCount>0) shadowMask*=shadowFor(uShadowKind[0],uShadowLightIndex[0],vWorld); " *
            "if(uShadowCount>1) shadowMask*=shadowFor(uShadowKind[1],uShadowLightIndex[1],vWorld); " *
            "gl_FragColor=vec4(fogOutput(uColor,viewDistance),uOpacity*(1.0-shadowMask)); return; } if(uMaterialMode==1){",
        "(o.materialType===\"phong\"?7:0)" =>
            "(o.materialType===\"phong\"?7:(o.materialType===\"shadow\"?8:0))",
    )
end

# MeshDistanceMaterial (distance.glsl.js:32-54), for exports that use it:
# material mode 9 writes vec4(d, 0, 0, 1), d the normalised distance of the
# fragment's world position to `distanceRef` over [depthNear, depthFar], after
# the clip test and the alpha test of map_fragment/alphamap_fragment/
# alphatest_fragment on diffuseColor = vec4(1) (as mode 2 does for
# MeshDepthMaterial with opacity 1), and before any lighting, tone mapping,
# encoding or fog.
const _WEB_DISTANCE_MATERIAL_REWRITES = (
    "uniform float uOpacity,uAlphaTest," => "uniform vec3 uDistanceRef; uniform float uOpacity,uAlphaTest,",
    "if(depthAlpha<uAlphaTest) discard; gl_FragColor=depthColor(vViewZ); return; }" =>
        "if(depthAlpha<uAlphaTest) discard; gl_FragColor=depthColor(vViewZ); return; } if(uMaterialMode==9){ float distanceAlpha=mix(1.0,colorTex(uMap,uv,uMapColorSpace).a,uUseMap)*mix(1.0,texture2D(uAlphaMap,alphaUv).g,uUseAlphaMap); if(distanceAlpha<uAlphaTest) discard; gl_FragColor=vec4(clamp((length(vWorld-uDistanceRef)-uDepthNear)/(uDepthFar-uDepthNear),0.0,1.0),0.0,0.0,1.0); return; }",
    "uniform1f(p,\"uDepthNear\",o.depthNear==null?0.1:o.depthNear);" =>
        "if(o.materialType===\"distance\"){ uniform1i(p,\"uMaterialMode\",9); uniform3v(p,\"uDistanceRef\",o.distanceRef); } uniform1f(p,\"uDepthNear\",o.depthNear==null?0.1:o.depthNear);",
)

# Point-light shadow lookups, for exports with a shadow-casting PointLight: the
# six faces share one 4 x 2 atlas, and the bilinear depth taps and PCF offsets
# of a lookup near a face edge were clamped to the whole atlas only, so they
# read the neighbouring face's texels (a lit pixel on a face seam inside a
# shadow). Each tap is clamped to the half-texel-inset cell of its face, as
# the CPU lookup clamps to the face (shadows.jl `_shadow_lookup`) and a cube
# face is sampled with clamp-to-edge.
const _WEB_POINT_SHADOW_CELL_REWRITES = Tuple(
    "float stored=shadowDepth$k(clamp(uv+off,0.0,1.0),vec2(uShadowTexel[$k]*0.25,uShadowTexel[$k]*0.5));" =>
        "float stored=shadowDepth$k(clamp(uv+off,pointAtlasOffset(i)/vec2(4.0,2.0)+vec2(uShadowTexel[$k]*0.125,uShadowTexel[$k]*0.25),(pointAtlasOffset(i)+1.0)/vec2(4.0,2.0)-vec2(uShadowTexel[$k]*0.125,uShadowTexel[$k]*0.25)),vec2(uShadowTexel[$k]*0.25,uShadowTexel[$k]*0.5));"
    for k in 0:1)

const _WEB_NO_VIEWER_FEATURES = (light_probes=false, shadow_settings=false, camera_offsets=false,
                                 srgb_textures=false, dfg_lut=false, normal_maps=false,
                                 three_tone_mapping=false, bezier_tracks=false,
                                 zero_length_clips=false, pingpong_finish=false,
                                 shadow_material=false, distance_material=false,
                                 point_shadows=false, environment_rotation=false,
                                 background_texture=false, scene_irradiance=false,
                                 shaded_wireframes=false, stencil=false, srgb_cube_background=false,
                                 normal_scale_xy=false, additive_clips=false,
                                 posed_displacement=false, shader_material=false)


# cube_uv_reflection_fragment.glsl.js (getFace, getUV, bilinearCubeUV,
# roughnessToMip, textureCubeUV) in GLSL ES 1.00, for the PMREM atlas the
# export writes (`_cube_uv_texture`): CUBEUV_MAX_MIP is the `maxMip` argument
# and the texel size follows from it as WebGLPrograms generateCubeUVSize derives
# it. It holds no double quote, so it can sit inside the viewer's JS strings.
const _WEB_CUBE_UV_GLSL =
    "float cubeUVFace(vec3 d){ vec3 a=abs(d); if(a.x>a.z){ if(a.x>a.y) return d.x>0.0?0.0:3.0; return d.y>0.0?1.0:4.0; } if(a.z>a.y) return d.z>0.0?2.0:5.0; return d.y>0.0?1.0:4.0; } " *
    "vec2 cubeUVCoord(vec3 d,float f){ vec2 uv; if(f==0.0) uv=vec2(d.z,d.y)/abs(d.x); else if(f==1.0) uv=vec2(-d.x,-d.z)/abs(d.y); else if(f==2.0) uv=vec2(-d.x,d.y)/abs(d.z); else if(f==3.0) uv=vec2(-d.z,d.y)/abs(d.x); else if(f==4.0) uv=vec2(-d.x,d.z)/abs(d.y); else uv=vec2(d.x,d.y)/abs(d.z); return 0.5*(uv+1.0); } " *
    "vec3 cubeUVBilinear(sampler2D m,vec3 d,float mipInt,float maxMip){ float f=cubeUVFace(d); float filterInt=max(4.0-mipInt,0.0); mipInt=max(mipInt,4.0); float faceSize=exp2(mipInt); vec2 uv=cubeUVCoord(d,f)*(faceSize-2.0)+1.0; if(f>2.0){ uv.y+=faceSize; f-=3.0; } uv.x+=f*faceSize+filterInt*48.0; uv.y+=4.0*(exp2(maxMip)-faceSize); return texture2D(m,uv*vec2(1.0/(3.0*max(exp2(maxMip),112.0)),1.0/(4.0*exp2(maxMip)))).rgb; } " *
    "float cubeUVMip(float r){ if(r>=0.8) return (1.0-r)/0.2-2.0; if(r>=0.4) return (0.8-r)*3.0/0.4-1.0; if(r>=0.305) return (0.4-r)/0.095+2.0; if(r>=0.21) return (0.305-r)/0.095+3.0; return -2.0*log2(1.16*r); } " *
    "vec3 cubeUVTexture(sampler2D m,vec3 d,float r,float maxMip){ float mip=clamp(cubeUVMip(r),-2.0,maxMip); float mipF=fract(mip), mipInt=floor(mip); vec3 c0=cubeUVBilinear(m,d,mipInt,maxMip); if(mipF==0.0) return c0; return mix(c0,cubeUVBilinear(m,d,mipInt+1.0,maxMip),mipF); } "

# Scene.environment on MeshLambertMaterial/MeshPhongMaterial (WebGLRenderer.js:
# 2205-2210, :2736-2740; lights_fragment_maps.glsl.js, lights_fragment_end.glsl.js):
# a drawable with `envIrradiance` adds PI · textureCubeUV(atlas, rotation · n, 1)
# · intensity to the irradiance its indirect diffuse light is made of, so
# ambient occlusion attenuates it. The atlas (`envIrradianceTexture`, a
# texture field resolved and re-uploaded like the others) is bound to unit 5,
# which only the roughness map and the matcap/gradient textures use, none of
# which a Lambert or Phong material has. Only exports with a scene environment
# get these rewrites.
const _WEB_SCENE_IRRADIANCE_REWRITES = (
    "  // An occluded sample passes no light" =>
        "  uniform sampler2D uSceneIrrMap; uniform float uUseSceneIrr, uSceneIrrIntensity, uSceneIrrMaxMip; uniform mat3 uSceneIrrRotation;\n" *
        "  " * _WEB_CUBE_UV_GLSL * "\n" *
        "  vec3 sceneIrradiance(vec3 n){ if(uUseSceneIrr<0.5) return vec3(0.0); return 3.141592653589793*cubeUVTexture(uSceneIrrMap,uSceneIrrRotation*n,1.0,uSceneIrrMaxMip)*uSceneIrrIntensity; }\n" *
        "  // An occluded sample passes no light",
    "if(!physical) indirectDiffuse=irradiance*gDiffuse*RECIPROCAL_PI;" =>
        "if(!physical) indirectDiffuse=(irradiance+sceneIrradiance(n))*gDiffuse*RECIPROCAL_PI;",
    "\"anisotropyTexture\"];" => "\"anisotropyTexture\",\"envIrradianceTexture\"];",
    "o.boneTex=o.textureSkin?makeBoneTexture(o):null;" =>
        "o.boneTex=o.textureSkin?makeBoneTexture(o):null; o.envIrradianceTex=makeTexture(o.envIrradianceTexture);",
    "function bindObjectTextures(o,objShadows){\n    if(o.mode===\"triangles\"){\n" =>
        "function bindObjectTextures(o,objShadows){\n    if(o.mode===\"triangles\"){\n" *
        "      if(o.envIrradianceTex) bindTextureUnit(5,gl.TEXTURE_2D,o.envIrradianceTex);\n",
    "if(o.tex) uniform1i(p,\"uMap\",0);" =>
        "uniform1f(p,\"uUseSceneIrr\",o.envIrradianceTex?1:0); if(o.envIrradianceTex){ uniform1i(p,\"uSceneIrrMap\",5); uniformMat3(p,\"uSceneIrrRotation\",o.envIrradiance.rotation); uniform1f(p,\"uSceneIrrIntensity\",o.envIrradiance.intensity); uniform1f(p,\"uSceneIrrMaxMip\",o.envIrradiance.maxMip); }\n      if(o.tex) uniform1i(p,\"uMap\",0);",
)

# Scene texture backgrounds (WebGLBackground.js, backgroundCube.glsl.js,
# background.glsl.js): after each view's clear, a full-viewport triangle draws
# the case's `backgroundTexture` with depth test and depth writes off. A cube
# is sampled along the camera ray through the pixel (for an orthographic
# camera, where that ray's line leaves the camera-centred unit box, the back
# face three.js's BackSide box shows; pixels the box misses keep the clear
# colour) times `rotation`; when blurred, its PMREM atlas `cubeUV` is sampled
# with textureCubeUV at roughness `blurriness`. A texture is sampled at the
# viewport coordinate through its UV transform.
# Both are scaled by the intensity and tone mapped only when the texture is
# not sRGB (material.toneMapped = getTransfer(colorSpace) !== SRGBTransfer).
# Only exports with a texture background get these rewrites.
const _WEB_BACKGROUND_TEXTURE_REWRITES = (
    "  function initGLResources(){\n" =>
        "  let backgroundProgram=null, backgroundQuad=null;\n" *
        "  const backgroundColorTexture=typeof makeColorTexture===\"function\"?makeColorTexture:makeTexture;\n" *
        "  const BACKGROUND_VSH=\"attribute vec2 aPosition; varying vec2 vNdc; void main(){ vNdc=aPosition; gl_Position=vec4(aPosition,1.0,1.0); }\";\n" *
        "  function backgroundFragmentShader(){ return \"#ifdef GL_FRAGMENT_PRECISION_HIGH\\nprecision highp float;\\n#else\\nprecision mediump float;\\n#endif\\n\"+\n" *
        "    \"varying vec2 vNdc; uniform float uKind, uOrtho, uIntensity, uBlur, uCubeUVMaxMip, uSrgb, uToneMapped, uToneExposure; uniform int uToneMapping, uOutputColorSpace; uniform samplerCube uCube; uniform sampler2D uTex, uCubeUV; uniform mat4 uInvPV; uniform vec3 uEye, uForward; uniform mat3 uRot, uUvTransform;\"+\n" *
        "    \"$(_WEB_CUBE_UV_GLSL)\"+\n" *
        "    \"vec3 toneMap(vec3 c){ c=max(c,vec3(0.0)); if(uToneMapping==0) return c; c*=uToneExposure; if(uToneMapping==2) c=c/(vec3(1.0)+c); else if(uToneMapping==3) c=(c*(2.51*c+0.03))/(c*(2.43*c+0.59)+0.14); return clamp(c,0.0,1.0); }\"+\n" *
        "    \"vec3 outputColor(vec3 c){ return uOutputColorSpace==1?mix(12.92*c,1.055*pow(c,vec3(1.0/2.4))-0.055,step(vec3(0.0031308),c)):c; }\"+\n" *
        "    \"vec3 srgbToLinear(vec3 c){ return mix(c/12.92,pow((c+vec3(0.055))/1.055,vec3(2.4)),step(vec3(0.04045),c)); }\"+\n" *
        "    \"void main(){ vec3 c; if(uKind<1.5){ vec4 q=uInvPV*vec4(vNdc,-1.0,1.0); vec3 o=q.xyz/q.w-uEye, d=o; if(uOrtho>0.5){ vec3 f=uForward+vec3(1e-9)*vec3(equal(uForward,vec3(0.0))); vec3 t1=(vec3(-0.5)-o)/f, t2=(vec3(0.5)-o)/f, lo=min(t1,t2), hi=max(t1,t2); float tin=max(max(lo.x,lo.y),lo.z), tout=min(min(hi.x,hi.y),hi.z); if(tin>tout) discard; d=o+f*tout; } d=uRot*d;\"+\n" *
        "    \" c=uBlur>0.0?cubeUVTexture(uCubeUV,d,uBlur,uCubeUVMaxMip):textureCube(uCube,d).rgb;\"+\n" *
        "    \" } else { vec2 uv=(uUvTransform*vec3((vNdc+1.0)*0.5,1.0)).xy; c=texture2D(uTex,uv).rgb; } if(uSrgb>0.5) c=srgbToLinear(c); c*=uIntensity; if(uToneMapped>0.5) c=toneMap(c); gl_FragColor=vec4(outputColor(c),1.0); }\"; }\n" *
        "  function drawBackgroundTexture(b,state,tm){\n" *
        "    const cube=b.kind===\"cube\", blurred=cube&&!!b.cubeUV, ct=cube&&!blurred?makeCubeTexture(b.env,true):null, atlas=blurred?makeTexture(b.cubeUV):null, tex=cube?null:backgroundColorTexture(b.texture);\n" *
        "    if(cube?(blurred?!atlas:!ct):!tex) return;\n" *
        "    if(!backgroundProgram){ backgroundProgram=program(BACKGROUND_VSH,backgroundFragmentShader()); backgroundQuad=buf([-1,-1,3,-1,-1,3]); }\n" *
        "    const p=backgroundProgram, v=state.view, ortho=!!(state.camera&&state.camera.type===\"orthographic\");\n" *
        "    useProgram(p); setBlending(false); setDepthTest(false); setDepthMask(false);\n" *
        "    initAttribs(); attrib(p,\"aPosition\",backgroundQuad,2); disableUnusedAttribs();\n" *
        "    // The cube and 2D samplers stay on different units (WebGL rejects a draw whose samplers of\n" *
        "    // two types share one).\n" *
        "    uniform1i(p,\"uCube\",0); uniform1i(p,\"uTex\",1); uniform1i(p,\"uCubeUV\",2);\n" *
        "    if(blurred) bindTextureUnit(2,gl.TEXTURE_2D,atlas); else if(cube) bindTextureUnit(0,gl.TEXTURE_CUBE_MAP,ct.texture); else { bindTextureUnit(1,gl.TEXTURE_2D,tex); uniformTexMatrix(p,\"uUvTransform\",b.texture); }\n" *
        "    uniform1f(p,\"uKind\",cube?1:2); uniform1f(p,\"uOrtho\",ortho?1:0); uniform1f(p,\"uIntensity\",b.intensity); uniform1f(p,\"uBlur\",blurred?b.blurriness:0); uniform1f(p,\"uCubeUVMaxMip\",blurred?b.maxMip:0);\n" *
        "    // PMREM and native sRGB uploads already return linear colors.\n" *
        "    const srgb=cube?Number(!!ct?.decodeSrgb):textureColorSpace(b.texture); uniform1f(p,\"uSrgb\",srgb);\n" *
        "    uniform1f(p,\"uToneMapped\",b.toneMapped?1:0); uniform1i(p,\"uToneMapping\",tm.mode); uniform1f(p,\"uToneExposure\",tm.exposure); uniform1i(p,\"uOutputColorSpace\",tm.output);\n" *
        "    uniformMat4(p,\"uInvPV\",M4.inv(M4.mul(state.proj,v))); uniform3v(p,\"uEye\",state.eye); uniform3v(p,\"uForward\",[-v[2],-v[6],-v[10]]);\n" *
        "    uniformMat3(p,\"uRot\",b.rotation||[1,0,0,0,1,0,0,0,1]);\n" *
        "    gl.drawArrays(gl.TRIANGLES,0,3); setDepthMask(true); setDepthTest(true);\n" *
        "  }\n" *
        "  function initGLResources(){\n    backgroundProgram=null; backgroundQuad=null;\n",
    "  function resetTextureUploads(c){\n" =>
        "  function resetTextureUploads(c){\n" *
        "    const bt=c.backgroundTexture; if(bt){ if(bt.env){ delete bt.env.__webglCubeTexture; delete bt.env.__webglSrgbCubeTexture; } if(bt.texture){ delete bt.texture.__webglTexture; delete bt.texture.__webglSrgbTexture; } if(bt.cubeUV) delete bt.cubeUV.__webglTexture; }\n",
    " currentDrawCamera=state.camera;" =>
        " if(active.backgroundTexture) drawBackgroundTexture(active.backgroundTexture,state,tm); currentDrawCamera=state.camera;",
)

# The background shader itself is inserted by a rewrite, so the tone mapping
# rewrite does not see it. Apply the same substitution when building its variant.
const _WEB_BACKGROUND_TEXTURE_THREE_TONE_REWRITES = let
    needle, replacement = first(_WEB_BACKGROUND_TEXTURE_REWRITES)
    (needle => replace(replacement, only(_WEB_THREE_TONE_MAPPING_REWRITES)),
     Base.tail(_WEB_BACKGROUND_TEXTURE_REWRITES)...)
end

# The texture background of a case (`Scene.background` holding a Texture or
# CubeTexture), written only when the scene has one.
function _web_write_background_texture_json(io::IO, scene::Scene, num_buf::Vector{UInt8})
    background = _scene_background_texture(scene)
    background === nothing && return nothing
    write(io, ",\"backgroundTexture\":{\"intensity\":")
    _js_write_num(io, _scene_background_intensity(scene), num_buf)
    # material.toneMapped = getTransfer(background.colorSpace) !== SRGBTransfer,
    # where a blurred background is its PMREM render target (linear).
    tone_mapped = true
    if background isa CubeTexture
        blurriness = _scene_background_blurriness(scene)
        write(io, ",\"kind\":\"cube\"")
        if blurriness > 0
            # WebGLBackground.js: the PMREM, sampled with textureCubeUV at
            # roughness = backgroundBlurriness.
            cube_uv = _cube_uv_map(background)
            write(io, ",\"cubeUV\":")
            _web_write_texture_json(io, _cube_uv_texture(cube_uv), num_buf)
            write(io, ",\"maxMip\":")
            _web_print_int(io, cube_uv.lod_max)
            write(io, ",\"blurriness\":")
            _js_write_num(io, blurriness, num_buf)
        else
            write(io, ",\"env\":")
            _web_write_env_json(io, background, num_buf)
            tone_mapped = _texture_colorspace_symbol(background.faces[1].colorspace) !== :srgb
        end
        # backgroundRotation: the transpose of the rotation, column-major.
        r = _RotatedEnvironmentMap(background, _scene_background_rotation(scene)).rotation
        write(io, ",\"rotation\":")
        _js_write_array(io, (r[1], r[4], r[7], r[2], r[5], r[8], r[3], r[6], r[9]), num_buf)
    else
        write(io, ",\"kind\":\"2d\",\"texture\":")
        _web_write_texture_json(io, background, num_buf)
        tone_mapped = _texture_colorspace_symbol(background.colorspace) !== :srgb
    end
    write(io, ",\"toneMapped\":")
    write(io, tone_mapped ? "true" : "false")
    write(io, '}')
    return nothing
end

# Scene.environmentRotation (WebGLMaterials.js:245, envmap_physical_pars_fragment
# `envMapRotation * reflectVec`): every environment lookup of the mesh program
# goes along `uEnvRotation * dir`, the transpose of the rotation each drawable
# carries as `envRotation` (identity without one). The wrapper is defined after
# envColor and the preprocessor renames the later calls, so the definition the
# other rewrite groups match stays as it is. Only exports with a rotated scene
# environment get it.
const _WEB_ENVIRONMENT_ROTATION_REWRITES = (
    "  float rectWeight(int i){ return i==1?0.8888889:0.5555556; }" =>
        "  uniform mat3 uEnvRotation; vec3 envColorRotated(vec3 dir,float rough){ return envColor(uEnvRotation*dir,rough); }\n" *
        "#define envColor envColorRotated\n" *
        "  float rectWeight(int i){ return i==1?0.8888889:0.5555556; }",
    "uniform1f(p,\"uUseEnvCubeMap\",o.envCubeTex?1:0);" =>
        "uniform1f(p,\"uUseEnvCubeMap\",o.envCubeTex?1:0); uniformMat3(p,\"uEnvRotation\",o.envRotation||(o.envRotation=[1,0,0,0,1,0,0,0,1]));",
)

mutable struct _WebViewerFeatureScan
    light_probes::Bool
    shadow_settings::Bool
    dfg_lut::Bool
    shadow_material::Bool
    distance_material::Bool
    point_shadows::Bool
    const textures::_WebTextureRegistry
    normal_maps::Bool
    shaded_wireframes::Bool
    stencil::Bool
    normal_scale_xy::Bool
    posed_displacement::Bool
    shader_material::Bool
end

# Which of the rewrite groups above an export needs. Like
# `_web_cases_have_material_features`, the walk visits every node, visible or not,
# including LOD levels, so it may include a group the page leaves unused but never
# omits one whose data the export writes.
function _web_cases_viewer_features(cases::AbstractVector{WebGLExportCase})
    scan = _WebViewerFeatureScan(false, false, false, false, false, false,
                                 _web_texture_registry(), false, false, false, false, false,
                                 false)
    camera_offsets = three_tone_mapping = false
    bezier = zero_length = pingpong = environment_rotation = background_texture = srgb = false
    scene_irradiance = srgb_cube_background = additive = false
    for case in cases
        _web_scan_viewer_features!(scan, case.scene)
        environment_rotation |= _scene_render_environment(case.scene) isa _RotatedEnvironmentMap
        scene_irradiance |= _scene_environment(case.scene) !== nothing
        background = _scene_background_texture(case.scene)
        background_texture |= background !== nothing
        srgb |= background isa Texture && background.colorspace === :srgb
        srgb_cube_background |= background isa CubeTexture &&
            iszero(_scene_background_blurriness(case.scene)) &&
            any(face -> face.colorspace === :srgb, background.faces)
        camera_offsets |= _web_camera_has_offset(case.camera)
        three_tone_mapping |= _web_tone_mapping_id(case.tone_mapping) > 3
        for clip in case.animations
            additive |= clip.blend_mode === :additive
            zero_length |= _web_zero_length_finite_clip(clip.duration, clip.loop, clip.repetitions)
            pingpong |= _web_clamped_pingpong_clip(clip.loop, clip.repetitions, clip.clamp_when_finished)
            for track in clip.tracks
                bezier |= _web_bezier_track(track)
                scan.normal_scale_xy |= _web_normal_scale_axis_track(track)
            end
        end
    end
    srgb = srgb || any(tex -> tex.colorspace === :srgb ||
                               (tex.colorspace isa AbstractString && tex.colorspace == "srgb"),
                       scan.textures.textures)
    return (light_probes=scan.light_probes, shadow_settings=scan.shadow_settings,
            camera_offsets=camera_offsets, srgb_textures=srgb, dfg_lut=scan.dfg_lut,
            normal_maps=scan.normal_maps, three_tone_mapping=three_tone_mapping,
            bezier_tracks=bezier, zero_length_clips=zero_length, pingpong_finish=pingpong,
            shadow_material=scan.shadow_material, distance_material=scan.distance_material,
            point_shadows=scan.point_shadows,
            environment_rotation=environment_rotation, background_texture=background_texture,
            scene_irradiance=scene_irradiance, shaded_wireframes=scan.shaded_wireframes,
            stencil=scan.stencil, srgb_cube_background=srgb_cube_background,
            normal_scale_xy=scan.normal_scale_xy, additive_clips=additive,
            posed_displacement=scan.posed_displacement, shader_material=scan.shader_material)
end

_web_clamped_pingpong_clip(loop, repetitions, clamp) =
    (loop === :pingpong || loop == "pingpong") && repetitions isa Real && repetitions >= 0 &&
    clamp === true

_web_zero_length_finite_clip(duration, loop, repetitions) =
    duration isa Real && duration <= 0 && loop != :once && loop != "once" &&
    repetitions isa Real && repetitions >= 0

_web_bezier_track(tr::Union{KeyframeTrack,NumberKeyframeTrack,MorphWeightsKeyframeTrack}) =
    tr.interpolation === :bezier
_web_bezier_track(::AbstractKeyframeTrack) = false

function _web_scan_viewer_features!(scan::_WebViewerFeatureScan, node::AbstractObject3D)
    node isa LightProbe && (scan.light_probes = true)
    node isa PointLight && node.cast_shadow && (scan.point_shadows = true)
    if node isa Union{DirectionalLight,PointLight,SpotLight}
        (_light_shadow_intensity(node) != 1.0 || !iszero(_light_shadow_normal_bias(node))) &&
            (scan.shadow_settings = true)
    end
    if hasproperty(node, :material)
        # Only "triangles" drawables run the mesh program (drawProgram); wireframes, lines,
        # points and sprites have their own shaders without the DFG term.
        mat = getproperty(node, :material)
        triangles = (node isa Union{Mesh,SkinnedMesh} ||
                     (node isa InstancedMesh && node.draw_mode === :triangles)) &&
                    !(mat isa AbstractMaterial && material_wireframe(mat))
        _web_scan_viewer_material!(scan, mat, triangles)
        mat isa AbstractMaterial && _material_displacement_active(mat) &&
            _web_posed_displacement(node) && (scan.posed_displacement = true)
        # A shaded wireframe runs the mesh program too, without texture maps
        # (`_wireframe_shaded`).
        if (node isa Union{Mesh,SkinnedMesh} ||
            (node isa InstancedMesh && node.draw_mode === :triangles)) &&
           mat isa AbstractMaterial && material_wireframe(mat) && _wireframe_shaded(mat)
            scan.shaded_wireframes = true
            _web_material_type(mat) == "lit" && (scan.dfg_lut = true)
        end
    end
    for child in get_children(node)
        _web_scan_viewer_features!(scan, child)
    end
    return nothing
end

function _web_scan_viewer_material!(scan::_WebViewerFeatureScan, mat, triangles::Bool)
    if mat isa AbstractVector
        for m in mat
            _web_scan_viewer_material!(scan, m, triangles)
        end
    elseif mat isa AbstractMaterial
        triangles && _web_material_type(mat) == "lit" && (scan.dfg_lut = true)
        triangles && (_web_material_normal_texture(mat) !== nothing ||
                      _web_material_clearcoat_normal_texture(mat) !== nothing) &&
            (scan.normal_maps = true)
        # Also for a shaded wireframe, which runs the mesh program and writes its scale.
        _web_per_axis_normal_scale(mat) && (scan.normal_scale_xy = true)
        mat isa ShadowMaterial && (scan.shadow_material = true)
        mat isa MeshDistanceMaterial && (scan.distance_material = true)
        mat isa ShaderMaterial && (scan.shader_material = true)
        scan.stencil |= material_state(mat).stencil_write
        _web_register_material_textures!(scan.textures, mat)
    end
    return nothing
end

_web_camera_has_offset(::Nothing) = false
_web_camera_has_offset(camera::PerspectiveCamera) =
    _camera_view_active(camera.view) || !iszero(camera.film_offset)
_web_camera_has_offset(camera::OrthographicCamera) = _camera_view_active(camera.view)
_web_camera_has_offset(camera::ArrayCamera) = any(_web_camera_has_offset, camera.cameras)
_web_camera_has_offset(camera) = false

# The same groups read back from an export's data JSON, for `_webgl_html`: the page it
# writes for the data of some cases equals `save_webgl_html`'s page for them unless the
# scene walk above enabled a group whose data the export leaves out. The data holds one
# literal JSON lacks, a camera's `Infinity` far plane, read as 0 (no group depends on it).
function _web_data_viewer_features(data_json::AbstractString)
    data = _json_parse(replace(data_json, "Infinity" => "0"))
    probes = shadow_settings = offsets = srgb = dfg = normal_maps = three_tm = false
    bezier = zero_length = pingpong = false
    shadow_material = distance_material = point_shadows = false
    environment_rotation = background_texture = scene_irradiance = false
    shaded_wireframes = stencil = srgb_cube_background = normal_scale_xy = additive = posed_displacement = shader_material = false
    cases = data isa AbstractDict ? get(data, "cases", nothing) : nothing
    cases isa AbstractVector || return _WEB_NO_VIEWER_FEATURES
    for case in cases
        case isa AbstractDict || continue
        for light in _web_json_list(case, "lights")
            light isa AbstractDict || continue
            get(light, "type", nothing) == "lightProbe" && (probes = true)
            get(light, "type", nothing) == "point" && get(light, "castShadow", false) === true &&
                (point_shadows = true)
            shadow = get(light, "shadow", nothing)
            shadow isa AbstractDict && (haskey(shadow, "intensity") || haskey(shadow, "normalBias")) &&
                (shadow_settings = true)
        end
        offsets |= _web_json_camera_has_offset(get(case, "camera", nothing))
        mode = get(case, "toneMappingMode", 0)
        mode isa Real && mode > 3 && (three_tm = true)
        for entry in _web_json_list(case, "textures")
            texture = entry isa AbstractDict ? get(entry, "texture", nothing) : nothing
            texture isa AbstractDict && get(texture, "colorspace", nothing) == "srgb" && (srgb = true)
        end
        for obj in _web_json_list(case, "objects")
            obj isa AbstractDict && get(obj, "mode", nothing) == "triangles" &&
                get(obj, "materialType", nothing) == "lit" && (dfg = true)
            obj isa AbstractDict && get(obj, "mode", nothing) == "triangles" &&
                ((get(obj, "normalTexture", nothing) !== nothing && !haskey(obj, "bumpScale")) ||
                 get(obj, "clearcoatNormalTexture", nothing) !== nothing) && (normal_maps = true)
            obj isa AbstractDict &&
                (get(obj, "normalScale", nothing) isa AbstractVector ||
                 get(obj, "clearcoatNormalScale", nothing) isa AbstractVector) &&
                (normal_scale_xy = true)
            obj isa AbstractDict && get(obj, "materialType", nothing) == "shadow" &&
                (shadow_material = true)
            obj isa AbstractDict && get(obj, "materialType", nothing) == "distance" &&
                (distance_material = true)
            obj isa AbstractDict && haskey(obj, "displacement") && (posed_displacement = true)
            obj isa AbstractDict && haskey(obj, "shader") && (shader_material = true)
            obj isa AbstractDict && haskey(obj, "envRotation") && (environment_rotation = true)
            obj isa AbstractDict && haskey(obj, "envIrradiance") && (scene_irradiance = true)
            obj isa AbstractDict && get(obj, "wireframe", false) === true &&
                (shaded_wireframes = true)
            if obj isa AbstractDict
                state = get(obj, "materialState", nothing)
                state isa AbstractDict && haskey(state, "stencil") && (stencil = true)
            end
        end
        background = get(case, "backgroundTexture", nothing)
        if background isa AbstractDict
            background_texture = true
            texture = get(background, "texture", nothing)
            texture isa AbstractDict && get(texture, "colorspace", nothing) == "srgb" && (srgb = true)
            env = get(background, "env", nothing)
            if env isa AbstractDict
                srgb_cube_background |= any(_web_json_list(env, "faces")) do face
                    face isa AbstractDict && get(face, "colorspace", nothing) == "srgb"
                end
            end
        end
        for clip in _web_json_list(case, "animations")
            clip isa AbstractDict || continue
            additive |= get(clip, "blendMode", nothing) == "additive"
            zero_length |= _web_zero_length_finite_clip(get(clip, "duration", nothing),
                                                        get(clip, "loop", "repeat"),
                                                        get(clip, "repetitions", -1))
            pingpong |= _web_clamped_pingpong_clip(get(clip, "loop", "repeat"),
                                                   get(clip, "repetitions", -1),
                                                   get(clip, "clampWhenFinished", false))
            for track in _web_json_list(clip, "tracks")
                track isa AbstractDict && get(track, "interpolation", nothing) == "bezier" &&
                    (bezier = true)
                track isa AbstractDict &&
                    get(track, "property", nothing) in ("normalScale", "clearcoatNormalScale") &&
                    !(get(track, "kind", nothing) == "number" && get(track, "component", 0) == 0) &&
                    (normal_scale_xy = true)
            end
        end
    end
    return (light_probes=probes, shadow_settings=shadow_settings, camera_offsets=offsets,
            srgb_textures=srgb, dfg_lut=dfg, normal_maps=normal_maps,
            three_tone_mapping=three_tm, bezier_tracks=bezier,
            zero_length_clips=zero_length, pingpong_finish=pingpong,
            shadow_material=shadow_material, distance_material=distance_material,
            point_shadows=point_shadows, environment_rotation=environment_rotation,
            background_texture=background_texture, scene_irradiance=scene_irradiance,
            shaded_wireframes=shaded_wireframes, stencil=stencil,
            srgb_cube_background=srgb_cube_background, normal_scale_xy=normal_scale_xy,
            additive_clips=additive, posed_displacement=posed_displacement,
            shader_material=shader_material)
end

function _web_json_list(dict::AbstractDict, key::String)
    value = get(dict, key, nothing)
    return value isa AbstractVector ? value : Any[]
end

function _web_json_camera_has_offset(camera)
    camera isa AbstractDict || return false
    (haskey(camera, "viewOffset") || haskey(camera, "filmOffset")) && return true
    return any(_web_json_camera_has_offset, _web_json_list(camera, "cameras"))
end

# Whether any node of an exported scene has a non-zero (or NaN) render order.
function _web_cases_have_render_order(cases::AbstractVector{WebGLExportCase})
    for case in cases
        _web_node_has_render_order(case.scene) && return true
    end
    return false
end

function _web_node_has_render_order(node::AbstractObject3D)
    value = getfield(node, :render_order)::Float64
    iszero(value) || return true
    for child in get_children(node)
        _web_node_has_render_order(child) && return true
    end
    return false
end

function _webgl_html(data_json::String, title::String; light_caps=(dir=4, point=4, spot=4, hemi=4, rect=4), chrome::Bool=true,
                     viewer_features=_web_data_viewer_features(data_json))
    io = IOBuffer(sizehint=170_000 + sizeof(data_json))
    _web_write_webgl_html(io, data_json, title; light_caps, chrome, viewer_features,
                          material_state=occursin("\"materialState\":", data_json),
                          alpha_to_coverage=occursin("\"alphaToCoverage\":true", data_json))
    return String(take!(io))
end

function _validate_webgl_case_ids(cases::AbstractVector{WebGLExportCase})
    ids = Set{String}()
    sizehint!(ids, length(cases))
    for case in cases
        case.id in ids &&
            throw(ArgumentError(
                "save_webgl_html requires unique WebGLExportCase ids; duplicate id $(repr(case.id))"))
        push!(ids, case.id)
    end
    return nothing
end

"""
    save_webgl_html(path, cases; title="Diff3D.jl Live WebGL Showcase", chrome=true)

Export one or more `WebGLExportCase`s to a standalone interactive HTML file.
The browser runtime is intentionally small; the scene data is produced from
Diff3D.jl objects, materials, instancing, and optional `AnimationClip`s.
With `chrome=false`, the header, playback controls, stats, case list, and
title bar are hidden via CSS (DOM ids retained for the JS runtime), leaving
a canvas-only page. A `title` that HTML cannot carry unchanged (one containing
U+0000, or invalid Unicode) throws an `ArgumentError`.

The complete export replaces `path` only after serialization succeeds. A failed
export leaves an existing destination intact. A destination symlink is replaced
without changing its target. On POSIX systems, existing regular-file permission
bits are preserved and new output files use owner-only read/write permissions.
"""
function save_webgl_html(path::String, cases::AbstractVector{WebGLExportCase};
                         title::String="Diff3D.jl Live WebGL Showcase", chrome::Bool=true)
    isempty(cases) && throw(ArgumentError("save_webgl_html requires at least one WebGLExportCase"))
    _web_validate_title(title)
    for case in cases
        _validate_webgl_export_case(case)
    end
    _validate_webgl_case_ids(cases)
    light_caps = _web_light_caps(cases)
    data_marker = "__DIFF3D_DATA_JSON__"
    data_statement = "  const DATA = $data_marker;"
    data_inserted = Ref(false)
    data_rewrite = data_statement => function (io::IO)
        data_inserted[] = true
        write(io, "  const DATA = ")
        _web_write_data_json_validated(io, cases)
        write(io, ';')
        return nothing
    end
    destination = abspath(path)
    mktemp(dirname(destination)) do temporary, io
        _web_write_webgl_html(io, data_marker, title; light_caps, chrome,
                              extra_rewrites=(data_rewrite,),
                              render_order=_web_cases_have_render_order(cases),
                              material_features=_web_cases_have_material_features(cases),
                              basic_specular_map=any(case -> _web_node_any_material(
                                  _web_basic_specular_env, case.scene), cases),
                              env_map_rotation=any(case -> _web_node_any_material(
                                  m -> _web_material_env_map_rotation(m) !== nothing, case.scene), cases),
                              phong_specular_strength=any(case -> _web_node_any_material(
                                  _web_phong_specular_strength, case.scene), cases),
                              viewer_features=_web_cases_viewer_features(cases),
                              material_state=any(case -> _web_node_has_material_state(case.scene), cases),
                              alpha_to_coverage=any(case -> _web_node_any_material(
                                  _web_material_slot_alpha_to_coverage, case.scene), cases))
        data_inserted[] || error("WebGL HTML data insertion marker missing")
        close(io)
        if isfile(destination) && !islink(destination)
            chmod(temporary, filemode(destination) & 0o777)
        end
        # Commit with a single libuv rename to avoid a delete or copy fallback.
        result = ccall(:jl_fs_rename, Int32, (Cstring, Cstring), temporary, destination)
        result < 0 && Base.uv_error("rename WebGL export to $(repr(path))", result)
    end
    return path
end
