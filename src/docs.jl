# --------------------------------------------------------------------------
# Public API docstrings.
#
# Implementation files keep the subsystem code compact; this file attaches
# Julia help-mode/Documenter docstrings to the broad exported surface.
# --------------------------------------------------------------------------

# `Base.Docs.hasdoc` was added in Julia 1.11; on older releases check the
# module's docstring metadata directly so existing docs are never clobbered.
@static if isdefined(Base.Docs, :hasdoc)
    const _hasdoc = Base.Docs.hasdoc
else
    _hasdoc(m::Module, s::Symbol) = haskey(Base.Docs.meta(m), Base.Docs.Binding(m, s))
end

const _API_TYPE_DOCS = Dict{Symbol,String}(
    :Vec2 => """
        Vec2(x, y)

    Two-component immutable vector. Supports arithmetic, `dot`, and use in UV
    coordinates and screen-space calculations.
    """,
    :Vec3 => """
        Vec3(x, y, z)

    Three-component immutable vector used for positions, directions, normals,
    scales, and RGB-like intermediate values. Arithmetic is allocation-light and
    compatible with `ForwardDiff.Dual` inputs.
    """,
    :Vec4 => """
        Vec4(x, y, z, w)

    Four-component homogeneous vector used by projection and clipping code.
    """,
    :Color3 => """
        Color3(r, g, b)
        Color3(0xffcc00)

    Linear RGB color with components conventionally in `[0, 1]`. Hex input uses
    sRGB byte ordering and returns normalized floating-point components.
    """,
    :Mat3 => """
        Mat3(elements)

    Column-major 3x3 matrix type used for compact linear transforms and normal
    calculations.
    """,
    :Mat4 => """
        Mat4()

    Column-major 4x4 transform/projection matrix. Access entries with
    `mat4_get(m, row, col)` using one-based row and column indices.
    """,
    :Quaternion => """
        Quaternion(x, y, z, w)

    Rotation quaternion used by cameras, scene graph transforms, animation, and
    interpolation. Use `quat_from_euler`, `quat_to_mat4`, and `quat_slerp` for
    common conversions.
    """,
    :Euler => """
        Euler(x, y, z[, order])

    Euler-angle rotation with explicit axis order. The positional `order`
    argument defaults to `:XYZ` when omitted. All six standard three.js
    orders are supported by `quat_from_euler`.
    """,
    :Object3D => """
        Object3D(; name="")

    Base mutable scene-graph node containing transform, visibility, parent, and
    child state. Use `add!`, `remove!`, `traverse`, and world-matrix helpers to
    manage hierarchy.

    Every node has the property `frustum_culled` (three.js `Object3D.frustumCulled`,
    a `Bool`, default `true`). `render!` and `render_msaa!` (and `render_tiled!` for
    blended wireframes) skip the view-frustum test for a mesh, instanced mesh or
    skinned mesh that sets it `false`, as three.js does for meshes, lines, points
    and sprites (WebGLRenderer `projectObject`); `render!`'s `frustum_cull=false`
    still turns culling off for every node. The CPU renderers cull with the
    bounds of the geometry they draw this frame (posed, morphed and displaced),
    so they never cull a visible object and the flag changes the work done, not
    the image. Lines, points and sprites, `render_pooled!`, shadow maps,
    `soft_render_scene` and the `save_webgl_html` viewer are never culled, and
    `save_gltf` does not write the flag (three.js `GLTFExporter` does not). `copy!` and `clone` copy it (three.js
    `Object3D.copy`). Assigning a value that is not a `Bool` raises an
    `ArgumentError`.
    """,
    :Scene => """
        Scene(; background=Color3(0,0,0), fog=nothing, name="Scene",
              environment=nothing, environment_intensity=1.0,
              environment_rotation=Euler(), background_intensity=1.0,
              background_blurriness=0.0, background_rotation=Euler())

    Root render container. Stores children plus background and optional `Fog` or
    `FogExp2` configuration.

    `scene.environment` (three.js `Scene.environment`, a [`CubeTexture`](@ref) or
    `nothing`) lights every material three.js gives it (WebGLRenderer.js:2205-2210,
    :2377, :2736-2740) when that material's `envmap` is `nothing`.
    `scene.environment_intensity` (three.js `environmentIntensity`, finite, default
    1) takes the place of the material's env-map intensity, and every lookup is
    taken along directions rotated by the inverse of `scene.environment_rotation`
    (three.js `environmentRotation`, an [`Euler`](@ref), default zero;
    WebGLMaterials.js:245) instead of the material's own rotation. A
    `MeshStandardMaterial` or `MeshPhysicalMaterial` is shaded exactly as if its
    `envmap` were the scene environment. A `MeshLambertMaterial` or
    `MeshPhongMaterial` receives, as three.js does through PMREM, the indirect
    diffuse light `color · textureCubeUV(pmrem, n, 1) · intensity` (attenuated by its
    ambient-occlusion map) and no cube-map reflection; the PMREM is a CPU port of
    three.js `PMREMGenerator.fromCubemap` (GGX VNDF prefilter, half-float atlas),
    built once per cube content and cached. As in three.js r186, faces narrower
    than 16 texels give a black PMREM lookup (the lookups read 16-texel tiles
    that the atlas, 4 · face height tall, does not hold), and faces narrower
    than 4 texels raise an `ArgumentError`. Other materials and materials with their own `envmap` ignore all
    three. `render!`, `render_msaa!`, `render_pooled!`, `render_tiled!`,
    `soft_render_scene` and `save_webgl_html` honour them (the viewer uploads the
    PMREM atlas as 8-bit texels, clipping values above 1 as it does for cube
    maps). Convert an equirectangular map with [`equirectangular_to_cubemap`](@ref)
    before assigning it. `copy!` and `clone` copy the intensity and rotation and a
    clone of the environment, as three.js `Scene.copy` does.

    `scene.background` is a `Color3`, or a [`Texture`](@ref) or [`CubeTexture`](@ref)
    drawn behind the scene as WebGLBackground does (assigning a colour removes a
    texture background). A `CubeTexture` is seen along each pixel's camera ray, with
    the lookup direction rotated by the inverse of `scene.background_rotation` (an
    `Euler`), its base level filtered seamlessly across faces and sRGB faces decoded
    before filtering, as WebGL 2 samples it. For `scene.background_blurriness > 0`
    (any finite real; three.js `backgroundBlurriness`, default 0) the cube's PMREM
    is sampled with textureCubeUV at roughness `background_blurriness`, which
    clamps the mip, so values above 1 blur as 1 does and values `<= 0` draw the
    sharp cube (the same 16-texel limit applies). Like `scene.environment` and Diff3D's Standard materials, the cube
    is not mirrored in X (three.js mirrors it). An orthographic camera sees the
    camera-centred unit box three.js draws, with the clear colour (black) around
    it. A `Texture` fills the viewport, sampled through its UV transform (blurriness
    does not apply to it, as in three.js). Both are scaled by
    `scene.background_intensity`, are not fogged, neither depth-tested nor written
    to depth, and the frame under them is cleared to black. `render!`,
    `render_msaa!`, `render_pooled!`, `render_tiled!` and `save_webgl_html` draw it
    (the viewer tone maps it unless it samples an sRGB texture directly, as three.js
    does); `soft_render_scene` raises an `ArgumentError` for a texture background.
    The CPU renderers sample the base level of a cube or texture background without
    minification filtering. `copy!` and `clone` copy a clone of the texture and the
    intensity, blurriness and rotation.

    Assigning a non-finite intensity or blurriness, a rotation that is not an
    `Euler` with finite angles, an environment that is not a `CubeTexture`, or a
    background texture with no texels or fewer than 3 channels raises an
    `ArgumentError`.
    """,
    :Group => """
        Group(; name="Group")

    Transform-only scene-graph container for organizing objects without adding
    geometry.
    """,
    :Mesh => """
        Mesh(geometry, material; kwargs...)

    Renderable triangle object combining a `BufferGeometry` and material. Meshes
    support hierarchy transforms, shadow flags, optional flat-shading override,
    and morph-target influences.
    """,
    :InstancedMesh => "Renderable mesh that draws one geometry/material pair at multiple instance transforms.",
    :LineObject => """
        LineObject(geometry, material; name="Line", cast_shadow=false, morph_target_influences, morph_target_names)

    Renderable line object with geometry and line material. `cast_shadow` draws it
    into the CPU shadow maps. `receive_shadow` (three.js `Object3D.receiveShadow`, a `Bool`, default `false`)
    has no effect with an unlit material, as in three.js, whose line, points and
    sprite shaders have no shadow terms; the CPU renderers and `save_webgl_html`
    draw these objects unlit, so `render!`/`render_msaa!` with shadow maps and a
    `save_webgl_html` scene with a shadow-casting light raise an `ArgumentError` for
    one that receives shadows with a lit material (Lambert, Phong, Standard,
    Physical or Toon, or a `ShadowMaterial`), which three.js would shade. `copy!`
    and `clone` copy it.
    """,
    :PointsObject => """
        PointsObject(geometry, material; name="Points", cast_shadow=false, morph_target_influences, morph_target_names)

    Renderable point-cloud object with geometry and point material. `cast_shadow`
    draws it into the CPU shadow maps. `receive_shadow` (three.js `Object3D.receiveShadow`, a `Bool`, default `false`)
    has no effect with an unlit material, as in three.js, whose line, points and
    sprite shaders have no shadow terms; the CPU renderers and `save_webgl_html`
    draw these objects unlit, so `render!`/`render_msaa!` with shadow maps and a
    `save_webgl_html` scene with a shadow-casting light raise an `ArgumentError` for
    one that receives shadows with a lit material (Lambert, Phong, Standard,
    Physical or Toon, or a `ShadowMaterial`), which three.js would shade. `copy!`
    and `clone` copy it.
    """,
    :LineSegments => "Line object rendered as independent segment pairs; its `cast_shadow` and `receive_shadow` behave as `LineObject`'s.",
    :LineLoop => "Line object rendered as a closed polyline; its `cast_shadow` and `receive_shadow` behave as `LineObject`'s.",
    :LineDashedMaterial => "Line material using `:lineDistance` attributes for dashed CPU and browser rendering.",
    :Sprite => """
        Sprite(material; name="Sprite", center=Vec2(0.5, 0.5))

    Camera-facing billboard object rendered from a sprite material.
    `cast_shadow` (three.js `Object3D.castShadow`, a `Bool`, default `false`) has no
    effect: as in three.js (Sprite.js; WebGLShadowMap `renderObject` draws only
    meshes, lines and points), no renderer draws a sprite into a shadow map.
    `receive_shadow` (three.js `Object3D.receiveShadow`, a `Bool`, default `false`)
    has no effect with an unlit material, as in three.js, whose line, points and
    sprite shaders have no shadow terms; the CPU renderers and `save_webgl_html`
    draw these objects unlit, so `render!`/`render_msaa!` with shadow maps and a
    `save_webgl_html` scene with a shadow-casting light raise an `ArgumentError` for
    one that receives shadows with a lit material (Lambert, Phong, Standard,
    Physical or Toon, or a `ShadowMaterial`), which three.js would shade. `copy!`
    and `clone` copy it.
    """,
    :Bone => "Scene-graph bone node used by `Skeleton` and `SkinnedMesh`.",
    :SkinnedMesh => "Mesh whose vertices are transformed by weighted skeleton bones, with optional morph-target influences and attached/detached bind matrices.",
    :Layers => "32-bit visibility/picking mask compatible with three.js layers.",
    :Fog => """
        Fog(; color=Color3(1, 1, 1), near=1.0, far=1000.0)

    Linear scene fog (three.js `Fog`). Each fragment at camera-space depth `d`
    takes `f = smoothstep(near, far, d)` (fog_fragment.glsl.js) and the CPU
    renderers write `mix(c, color, f)` in linear radiance, before tone mapping
    and sRGB encoding by [`output_pass`](@ref). That is exactly three.js
    rendering into a linear render target followed by `OutputPass`. Drawing
    straight to an sRGB canvas, three.js r186 mixes after the output
    conversion, with the fog colour uploaded in the output colour space
    (fog_fragment follows colorspace_fragment; WebGLMaterials
    `refreshFogUniforms`): `mix(srgb(tonemap(c)), srgb(color), f)`. Partly
    fogged pixels therefore differ from a three.js canvas render: a black
    surface under `FogExp2(Color3(0.6, 0.6, 0.6), 0.15)` at depth 5.5 encodes
    to 148/255 here and 100/255 on the canvas. Pixels with `f = 0` agree, and
    so do pixels with `f = 1` without tone mapping (three.js does not
    tone-map the fog colour).
    """,
    :FogExp2 => """
        FogExp2(; color=Color3(1, 1, 1), density=0.00025)

    Exponential-squared scene fog (three.js `FogExp2`): each fragment at
    camera-space depth `d` takes `f = 1 - exp(-(density * d)^2)`
    (fog_fragment.glsl.js). Blending happens in linear space as described for
    [`Fog`](@ref): identical to three.js with a linear render target and
    `OutputPass`, different from three.js drawing straight to an sRGB canvas,
    which mixes the encoded colour with the encoded fog colour.
    """,
    :StereoCamera => "Pair of perspective cameras offset for stereo rendering.",
    :ArrayCamera => "Container for multiple sub-cameras rendered as an array.",
    :BufferAttribute => "Named flat vertex attribute with `data` and `item_size` fields.",
    :BufferGeometry => """
        BufferGeometry()
        BufferGeometry(positions, normals, uvs, indices, n_vertices, n_faces)

    Indexed triangle geometry stored in flat arrays. Positions, normals, and UVs
    use one-based Julia indexing; indices are one-based triangle indices. Use
    `set_draw_range!` to restrict rendering to a one-based draw-entry range.
    """,
    :SphereGeometry => "UV sphere geometry with configurable width and height segments.",
    :PlaneGeometry => "Subdivided XY plane geometry with +Z normals.",
    :CylinderGeometry => "Cylinder/cone-family geometry with side and cap triangles.",
    :ConeGeometry => "Cone geometry built on the cylinder generator.",
    :TorusGeometry => "Torus geometry with radial and tubular segment controls.",
    :TorusKnotGeometry => "Torus-knot geometry sampled along a parametric knot curve.",
    :RingGeometry => "Flat annulus/ring geometry.",
    :CircleGeometry => "Flat filled circle geometry.",
    :PolyhedronGeometry => "Generic polyhedron geometry with optional subdivision/detail.",
    :IcosahedronGeometry => "Icosahedron-derived polyhedron geometry.",
    :OctahedronGeometry => "Octahedron-derived polyhedron geometry.",
    :TetrahedronGeometry => "Tetrahedron-derived polyhedron geometry.",
    :DodecahedronGeometry => "Dodecahedron-derived polyhedron geometry.",
    :LatheGeometry => "Surface of revolution generated from a 2D profile.",
    :CatmullRomCurve => "Catmull-Rom spline curve with uniform, centripetal, or chordal parameterization.",
    :NURBSCurve => "Rational B-spline curve with weighted `Vec4` control points.",
    :NURBSSurface => "Tensor-product rational B-spline surface.",
    :NURBSVolume => "Tensor-product rational B-spline volume evaluator.",
    :CapsuleGeometry => "Capsule/capsule-like geometry with cylindrical body and round caps.",
    :MeshBasicMaterial => "Unlit mesh material with optional color, AO, light, and alpha maps, opacity, and side mode.",
    :MeshLambertMaterial => "Diffuse Lambert material with optional normal, AO, and light maps for light-dependent matte shading.",
    :MeshPhongMaterial => "Phong material with diffuse/specular highlights, optional specular/glossiness, normal, AO, and light maps, vertex colors, and local clipping planes.",
    :MeshStandardMaterial => "Metallic-roughness PBR-style material.",
    :MeshPhysicalMaterial => "Extended physical material with clearcoat, sheen, transmission, anisotropy, and related terms.",
    :MeshNormalMaterial => "Debug material visualizing interpolated normals as color.",
    :MeshMatcapMaterial => "Matcap-style view-facing material approximation with optional albedo, alpha, normal, matcap, and wireframe fields.",
    :MeshDepthMaterial => "Depth-visualization material with basic/RGBA/RGB/RG packing modes plus map alpha, alpha-map, and wireframe fields.",
    :SpriteMaterial => "Material for billboard sprites.",
    :LineBasicMaterial => "Constant-color material for line primitives.",
    :PointsMaterial => "Material for square point sprites. Size is in render-target pixels; depth attenuation applies to perspective cameras.",
    :ShaderMaterial => "Material carrying an executable Julia fragment function for CPU rendering.",
    :Texture => "2D texture storing channel data, sampling mode, wrapping, color space, and mipmaps.",
    :DataTexture => "Texture backed directly by numeric array data.",
    :CanvasTexture => "Texture intended for generated/canvas-style image data.",
    :DepthTexture => "Single-channel depth texture.",
    :CubeTexture => "Six-face cubemap texture sampled by direction.",
    :AmbientLight => "Uniform scene light independent of direction.",
    :DirectionalLight => "Distant light with direction derived from its transform.",
    :PointLight => "Omnidirectional light with distance attenuation.",
    :SpotLight => "Cone light with angle, penumbra, and distance attenuation.",
    :HemisphereLight => "Sky/ground two-color ambient light.",
    :RectAreaLight => "Area-light approximation with rectangular dimensions.",
    :RenderTarget => "CPU render buffer containing RGB color and depth arrays. Pass `stencil=true` to also allocate an 8-bit stencil array for stencil-enabled materials.",
    :EffectComposer => "Post-processing pipeline composed of image pass functions.",
    :BenchResult => "Benchmark summary returned by `benchmark_render`.",
    :Ray => "Ray with origin and direction.",
    :Plane => "Plane represented by normal and constant.",
    :Box3 => "Axis-aligned 3D bounding box.",
    :BoundingSphere => "Bounding sphere with center and radius.",
    :Triangle => "Triangle utility type storing three `Vec3` vertices.",
    :Line3 => "Finite line segment between two `Vec3` endpoints.",
    :Spherical => "Spherical coordinate triple.",
    :Cylindrical => "Cylindrical coordinate triple.",
    :Frustum => "Camera frustum represented by six planes.",
    :Raycaster => "Scene-picking helper that intersects rays with meshes, lines, points, sprites, and layers.",
    :TransformControls => "Translate/rotate/scale manipulator state for an attached object.",
    :QuaternionKeyframeTrack => "Quaternion keyframe track using spherical or step interpolation.",
    :CubicSplineKeyframeTrack => "Cubic Hermite spline keyframe track.",
    :CubicSplineQuaternionKeyframeTrack => "Cubic spline quaternion keyframe track.",
    :CubicSplineMorphWeightsKeyframeTrack => "Cubic spline morph-weight keyframe track.",
    :GLTFAsset => "Structured result from `load_gltf_asset`/`load_glb_asset` with `scene` and `animations` fields.",
    :WebGLExportCase => "Named scene/camera case exported by `save_webgl_html`.",
)

const _API_FUNCTION_DOCS = Dict{Symbol,String}(
    :add! => "Add a child object to a parent scene-graph node, reparenting from any previous parent.",
    :remove! => "Remove a child object from a parent scene-graph node if present.",
    :traverse => "Visit an object and its descendants in depth-first order.",
    :collect_meshes => "Collect visible mesh-like objects under a scene-graph root, skipping subtrees whose root has `visible == false`.",
    :compute_world_matrix => "Return an object's world transform matrix by composing ancestor transforms.",
    :compute_world_matrices => "Build a cache of world matrices for a scene-graph subtree.",
    :projection_matrix => "Return the projection matrix for a camera.",
    :projection_matrix_from_params => "Construct a perspective projection matrix from scalar `fov` (radians), `aspect`, `near`, and `far`, preserving differentiated scalar types.",
    :view_matrix => "Return the camera view matrix.",
    :view_matrix_from_params => "Construct a view matrix from the nine scalar components of the eye position, target, and up vector, preserving differentiated scalar types.",
    :clear! => "Clear the render target color and depth buffers and reset its stencil values to zero when present.",
    :audio_duration => "Return the duration in seconds for decoded audio buffer data.",
    :get_attribute => "Return a named geometry attribute.",
    :has_attribute => "Return whether a geometry attribute exists.",
    :apply_morph_targets => "Apply morph-position target attributes to geometry vertices.",
    :texture_transform_uv => "Apply a texture transform to UV coordinates.",
    :collect_lights => "Collect visible lights under a scene root, skipping subtrees whose root has `visible == false`.",
    :shade_mesh_faces => "Shade all mesh faces with a chosen material/lights configuration. Pass `camera_view=view_matrix(camera)` for camera-oriented depth output and camera-roll-aware textured matcap lookup; without it, depth uses the default view from `cam_pos` and matcap lookup assumes an unrolled world-Y-up camera. For orthographic two-sided shading, pass the camera's constant world-space backward direction as `ortho_dir`.",
    :shade_face => "Shade one geometry face. Textured `MeshMatcapMaterial` accepts `camera_view=view_matrix(camera)` for camera-roll-aware lookup.",
    :light_contribution => "Compute a light's contribution at a point.",
    :ray_triangle_intersect => "Intersect a ray with a triangle.",
    :pointerlock_move! => "Apply pointer-lock mouse movement.",
    :drag_start! => "Start dragging a managed object.",
    :drag_pick_start! => "Start dragging the nearest raycast-managed object.",
    :drag_move! => "Move the active drag target.",
    :drag_end! => "End the current drag operation.",
    :transform_set_mode! => "Set transform controls mode.",
    :transform_set_space! => "Set transform controls coordinate space.",
    :transform_set_enabled! => "Enable or disable transform-control application.",
    :transform_set_axis! => "Set the transform-control axis mask.",
    :transform_set_translation_snap! => "Set transform-control translation snap distance.",
    :transform_set_rotation_snap! => "Set transform-control rotation snap angle.",
    :transform_set_scale_snap! => "Set transform-control scale snap increment.",
    :transform_apply! => "Apply a transform-control delta.",
    :grayscale_pass => "Post-processing pass converting RGB to grayscale.",
    :reinhard_pass => "Post-processing pass applying Reinhard tone mapping.",
    :aces_pass => "Post-processing pass applying ACES-style tone mapping.",
    :srgb_pass => "Post-processing pass converting linear RGB to sRGB.",
    :add_pass! => "Append a post-processing pass to an `EffectComposer`.",
    :render_lines! => "Rasterize line objects into a target.",
    :base64_decode => "Decode base64 text into bytes.",
)

const _GENERIC_DOCS = Dict{Symbol,String}(
    :dot => "Dot product for Diff3D.jl vector types.",
    :cross => "Cross product: a `Vec3` for two `Vec3` values, and for two `Vec2` values the scalar `a.x * b.y - a.y * b.x` (three.js `Vector2.cross`).",
    :norm => "Euclidean vector norm of a `Vec2`, `Vec3` or `Vec4`.",
    :normalize => "Return a `Vec2`, `Vec3` or `Vec4` divided by its length; a zero-length vector returns the zero vector.",
    :lerp => "Linear interpolation between values: `Vec2`, `Vec3` and `Vec4` component-wise, and numbers as `(1 - t) * x + t * y` (three.js `MathUtils.lerp`).",
    :distance => "Euclidean distance between two points.",
    :mat4_get => "Return one 1-based row/column entry from a `Mat4`.",
    :mat4_multiply => "Matrix product for two `Mat4` values.",
    :mat4_transform_vec4 => "Transform a homogeneous `Vec4` by a matrix.",
    :mat4_transform_point => "Transform a 3D point by a matrix with homogeneous divide.",
    :mat4_transform_direction => "Transform a direction by the linear part of a matrix.",
    :mat4_translation => "Construct a translation matrix.",
    :mat4_scaling => "Construct a scaling matrix.",
    :mat4_rotation_x => "Construct an X-axis rotation matrix.",
    :mat4_rotation_y => "Construct a Y-axis rotation matrix.",
    :mat4_rotation_z => "Construct a Z-axis rotation matrix.",
    :mat4_look_at => "Construct a view matrix looking from `eye` to `target`.",
    :mat4_perspective => "Construct a perspective projection matrix.",
    :mat4_inverse => "Return the inverse of a `Mat4`.",
    :mat4_transpose => "Return the transpose of a `Mat4`.",
    :quat_from_euler => "Convert Euler angles to a quaternion.",
    :quat_to_mat4 => "Convert a quaternion to a rotation matrix.",
    :quat_multiply => "Hamilton product of two quaternions.",
    :quat_normalize => "Return a normalized quaternion.",
    :quat_dot => "Quaternion dot product.",
    :box3_expand_by_point => "Return a bounding box expanded to include a point.",
    :plane_distance_to_point => "Signed distance from a plane to a point.",
    :clamp_color => "Clamp color components to `[0, 1]`.",
    :triangle_normal => "Return a triangle normal.",
    :triangle_area => "Return a triangle area.",
    :triangle_centroid => "Return a triangle centroid.",
    :triangle_contains_point => "Return whether a point lies inside a triangle.",
    :line3_delta => "Return segment delta vector.",
    :line3_length => "Return segment length.",
    :line3_center => "Return segment midpoint.",
    :line3_at => "Return point along segment at parameter `t`.",
    :line3_closest_point => "Return closest point on segment to a point.",
    :spherical_to_cartesian => "Convert spherical coordinates to `Vec3`.",
    :cartesian_to_spherical => "Convert `Vec3` to spherical coordinates.",
    :cylindrical_to_cartesian => "Convert cylindrical coordinates to `Vec3`.",
    :cartesian_to_cylindrical => "Convert `Vec3` to cylindrical coordinates.",
    :frustum_contains_point => "Return whether a point is inside a `Frustum`, or inside any frustum of a `FrustumArray`.",
    :frustum_intersects_sphere => "Return whether a sphere intersects a `Frustum`, or any frustum of a `FrustumArray`.",
    :frustum_intersects_box => "Return whether a box intersects a `Frustum`, or any frustum of a `FrustumArray`.",
    :get_position => "Return an object's position vector.",
    :get_rotation => "Return an object's Euler rotation.",
    :get_scale => "Return an object's scale vector.",
    :get_children => "Return an object's child vector.",
    :get_parent => "Return an object's parent or `nothing`.",
    :is_visible => "Return object visibility.",
    :instanced_count => "Return the number of instances in an `InstancedMesh`.",
    :set_instance_matrix! => "Set one instance transform matrix.",
    :get_instance_matrix => "Return one instance transform matrix.",
    :set_instance_color! => "Set one instance color multiplier.",
    :get_instance_color => "Return one instance color multiplier.",
    :collect_instanced => "Collect instanced mesh objects under a root.",
    :add_lod_level! => "Add an object/distance level to an `LOD`.",
    :calculate_inverses! => "Recompute a skeleton's inverse-bind matrices from current bone world transforms.",
    :bind_skeleton! => "Bind a skeleton to a skinned mesh and update its bind matrix metadata.",
    :layers_set! => "Set an object's layer mask.",
    :layers_enable! => "Enable one layer bit.",
    :layers_disable! => "Disable one layer bit.",
    :layers_toggle! => "Toggle one layer bit.",
    :layers_enable_all! => "Enable all layer bits.",
    :layers_disable_all! => "Disable all layer bits.",
    :catmull_rom_point => "Evaluate a `CatmullRomCurve` at a normalized parameter.",
    :catmull_rom_points => "Sample a `CatmullRomCurve` into evenly spaced parameter values.",
    :CatmullRomCurveGeometry => "Build polyline BufferGeometry sampled from a Catmull-Rom curve.",
    :nurbs_point => "Evaluate a NURBS curve, surface, or volume at normalized parameters.",
    :NURBSCurveGeometry => "Build polyline BufferGeometry sampled from a NURBS curve.",
    :csg_evaluate => "Dispatch a CSG boolean operation by symbol.",
    :get_vertex => "Return geometry vertex `i` as `Vec3`.",
    :get_normal => "Return geometry normal `i` as `Vec3`.",
    :get_face => "Return one triangle face as one-based vertex indices.",
    :compute_face_normal => "Compute one face normal from geometry positions.",
    :count_triangles => "Return the number of triangles in geometry.",
    :material_opacity => "Return material opacity.",
    :material_transparent => "Return material transparency flag.",
    :is_transparent_material => "Return whether a material should be alpha-composited.",
    :material_depth_test => "Return whether a material participates in depth testing.",
    :material_depth_write => "Return whether a material writes to the depth buffer.",
    :material_alpha_test => "Return a material's alpha-test cutoff.",
    :material_wireframe => "Return whether a material requests wireframe rendering.",
    :material_side => "Return material side/culling mode.",
    :tone_map_reinhard => "Apply Reinhard tone mapping.",
    :tone_map_aces => "Apply ACES-style tone mapping.",
    :linear_to_srgb => "Convert linear RGB values to sRGB.",
    :srgb_to_linear => "Convert sRGB values to linear RGB.",
    :image_to_uint8 => "Convert image values to clamped `UInt8` data.",
    :AbstractObject3D => "Abstract supertype for scene-graph objects.",
    :AbstractFog => "Abstract supertype for fog models.",
    :AbstractCamera => "Abstract supertype for camera objects.",
    :AbstractMaterial => "Abstract supertype for materials.",
    :AbstractLight => "Abstract supertype for lights.",
    :AbstractKeyframeTrack => "Abstract supertype for animation keyframe tracks."
)

for docs in (_API_TYPE_DOCS, _API_FUNCTION_DOCS, _GENERIC_DOCS)
    for (name, text) in docs
        isdefined(@__MODULE__, name) || continue
        _hasdoc(@__MODULE__, name) && continue
        @eval @doc $text $name
    end
end

nothing
