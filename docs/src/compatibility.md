# Compatibility

This contract defines the supported surface for Diff3D 2.x. Consult the
documentation for the package version you use; development documentation can
include unreleased work.

## Public API and versioning

The public API comprises exported names, their documented constructors and
methods, keyword arguments and defaults, return values, and documented object
properties. Examples in the documentation use this surface. Julia indexing is
one-based, camera field of view and rotations use radians, and transform
matrices use column-major storage.

The 2.x series preserves that documented behavior. Compatible additions use a
minor release; incompatible public changes require a major release. A deprecated
API continues to work throughout 2.x and has a documented replacement before
removal in a later major release. Correctness fixes restore the documented
behavior and may change previously incorrect pixels or derivatives.

Where three.js r186 defines a behavior or a default and this page does not list
a deliberate difference, the three.js behavior is the documented behavior.
Version 2.0 changed defaults, vertex orders, color spaces and lighting where 1.x
departed from three.js without saying so; the
[migration notes](https://github.com/jake-w-liu/Diff3D.jl/blob/main/release/2.0/migration.md)
list every such change.

Unexported helpers, internal cache fields, automatically generated constructors
that are not documented, generated HTML implementation details, and
`window.__diff3dDebug` are internal. Object IDs identify nodes within a running
process; they are not persistent asset identifiers. Floating-point rounding,
exact allocation counts, and compiler-generated code are not compatibility
guarantees.

The [API reference](api.md) is the entry point for supported calls. A matching
three.js name does not imply identical arguments, implementation, or backend
support.

Geometry generators follow three.js r186 vertex placement, vertex and index
order, UVs, normals, and defaults, with these deliberate differences:
`ExtrudeGeometry` defaults to `bevel_enabled=false` (three.js enables a bevel by
default); extrusion along a polyline `extrude_path` keeps smooth shared side
normals and per-ring UVs rather than three.js's flat faces and world-space UVs;
`ShapeGeometry`, `ExtrudeGeometry` and `TextGeometry` triangulate with Diff3D's
ear clipper by default, so triangle and vertex order differ from three.js
(`triangulation=:earcut` selects a port of three.js Earcut that reproduces
them); generators do not add
three.js's per-part draw groups, because the renderers draw a mesh with one
material; `CylinderGeometry` caps share one center vertex instead of one per
segment; and where three.js returns NaN or a collapsed shape from overflow or
underflow (extreme radii, control points near `floatmax`, zero-height open
cylinders), Diff3D returns the finite geometry. `merge_geometries` keeps
`with_groups=true` as its default, and the `apply_matrix4!` family also
transforms morph targets.

## Rendering backends

| Entry point | Supported role | Boundaries |
|---|---|---|
| `render!`, `render_msaa!` | CPU rendering of scenes, including mesh, instance, skin, line, point, and sprite paths | Hard visibility and depth decisions are discrete. Use the documented options of each entry point. |
| `render_pooled!` | CPU rendering of opaque triangle meshes, posed skins, and instances; flat shading unless a mesh sets `flat_shading=false` | Skips transparent and wireframe meshes and standalone line/point/sprite primitives. |
| `render_tiled!` | CPU rendering of opaque triangle meshes, posed skins, and instances, including mesh wireframes; flat shading unless a mesh sets `flat_shading=false` | Standalone line/point/sprite objects are not drawn. Use `render!` for scenes requiring general transparency. |
| `soft_render` | Soft triangle rasterization from explicit vertices, faces, face colors, and a view-projection matrix | Soft coverage and depth blending define a different image model from hard rasterization. |
| `differentiable_render` | Build explicit soft-render inputs from a parameter vector | `setup_fn(params)` must return the documented five values and preserve differentiated scalar types. |
| `soft_render_scene` | Extract and soft-render visible triangle meshes, posed skins, and triangle instances | Scene extraction stores `Float64` geometry/colors; use explicit inputs for geometry/camera derivatives. |
| `save_webgl_html` | Standalone interactive browser export | Uses WebGL 1 with the built-in materials and `ShaderMaterial` GLSL ES 1.00 sources. It does not execute Julia callbacks or support WebGPU or WebXR. |

`ShaderMaterial(program=...)` executes a Julia CPU fragment callback, and the
browser export compiles the material's `vertex_shader` and `fragment_shader`
instead, with the uniforms and attributes three.js declares for a
`ShaderMaterial` (`modelMatrix`, `modelViewMatrix`, `projectionMatrix`,
`viewMatrix`, `normalMatrix`, `cameraPosition`, `isOrthographic`, `position`,
`normal`, `uv`) and the geometry's other attributes by name. Nothing checks
that the two produce the same image. Export rejects a material without both
GLSL sources, and sources with `#include` chunks or a `#version` line. Meshes
are posed before the shader runs. As in three.js, such a material gets no fog,
lights, clipping planes, tone mapping or output encoding; its output is written
as it is. Browser export is a scene export, not a live connection to
subsequent Julia scene mutations.

Exported fragment shaders request `highp` float precision when the browser's
context reports it and fall back to `mediump` otherwise. WebGL 1 only guarantees
10-bit `mediump` floats, which is too coarse for interpolated texture
coordinates. A context without fragment `highp` support therefore renders
textured surfaces less precisely than the validated environments.

WebGL 1 textures whose dimensions are not powers of two use clamp-to-edge
wrapping and base-level nearest or linear filtering. Exported cube maps follow
the same restriction: their authored mipmaps are not uploaded and their maximum
LOD is zero. Use power-of-two faces for mipmapped browser environment maps.
For a partial power-of-two authored chain, the exporter fills the physical mip
pyramid from the base before uploading the authored levels. Explicit environment
LOD remains capped at the last authored level; automatic minification can reach
the generated tail. Supply a complete chain to author every sampled level.

`render!` uses `threaded=true` by default. With multiple Julia threads it
can split opaque per-pixel draws into row bands. A Julia `ShaderMaterial`
program keeps that pass serial. Use `threaded=false` to opt out.

Cache call forms are `render!(target, scene, camera; cache=RenderCache())`,
`render_pooled!(target, scene, camera, RenderCache())`, and
`render_tiled!(target, scene, camera; tiles=1, cache=[RenderCache()])`.
For tiled rendering, supply at least
`min(tiles, target.height, Threads.nthreads())` distinct caches. The function
does not enlarge a caller-supplied cache vector.

For a CPU scene that uses material stencil testing, construct its render
target with `stencil=true`. The stencil buffer clears alongside color and
depth, including within a scissor or array-camera viewport. The browser
export requests a stencil buffer when any exported material enables it.
`soft_render_scene` raises `ArgumentError` for a stencil-enabled material.

The browser export raises `ArgumentError` for scene content its viewer cannot
represent rather than dropping it, such as a `ShaderMaterial` without GLSL
sources. The viewer decodes sRGB textures before filtering,
as the CPU renderers and WebGL 2 do, when the browser provides `EXT_sRGB`;
without that extension it decodes after filtering. It requires
`OES_standard_derivatives`, and its `tone_mapping=:aces` is the Narkowicz
approximation (`tone_map_aces`), not three.js `ACESFilmicToneMapping`.

CPU, soft, and browser images are not promised to be pixel-identical. Coverage,
precision, lighting/material implementations, filtering, and antialiasing can
differ. The example registry records the scope of each upstream example match;
its partial examples are not a complete three.js conformance suite.

## Deliberate differences from three.js

Besides the geometry and export differences above, these behaviors differ from
three.js r186 on purpose:

- Rendering: opaque triangles use an inclusive edge rule rather than the GPU
  top-left rule, so the owner of a shared-edge pixel at exactly equal depth is
  the later-drawn triangle. Opaque meshes are ordered by depth and object id,
  not grouped by material. Each instance of a transparent `InstancedMesh` is
  sorted by its own depth. Lines are sampled at integer pixel positions, and
  point size attenuation scales with the camera-to-target distance.
  On the CPU, transparent surfaces and fog blend in linear light, as three.js does when it
  renders to a linear target followed by `OutputPass`; three.js drawing
  straight to an sRGB canvas blends the encoded colours instead (white at
  opacity 0.5 over black stores linear 0.5, which encodes to 188/255, where the
  canvas shows 127/255). The exported viewer applies fog after tone mapping
  and output encoding.
- Shading: ambient and fill light, the transmission background, anisotropy
  (isotropic broadening) and rect-area lights (a 3x3 quadrature of the
  point-light BRDF rather than LTC) use Diff3D's own models. Direct lighting of
  the Standard and Physical materials follows the three.js BRDF. The browser
  export evaluates ambient light the three.js way, so a metallic surface lit
  mostly by ambient light renders brighter on the CPU than in the browser.
- Lights and shadows: IES profiles normalize candela linearly (three.js squares
  it). The shadow bias is a positive depth offset with default `3e-3` and a
  default PCF radius of 0. `shadow_normal_bias` offsets along the shaded normal.
- Textures: `Texture` keeps its own defaults for wrap mode, color space and
  minification filter, and the first row of a `DataTexture` array is the top
  of the image (in three.js, with `flipY = false`, it is the bottom). Cube textures
  are not mirrored in X, so `light_probe_from_cube_texture` coefficients 4, 5
  and 8 have the opposite sign to three.js for the same images.
- Cameras and lights keep their 1.x construction defaults: `PerspectiveCamera`
  has a 45° field of view and `far = 1000` (three.js: 50° and 2000),
  `OrthographicCamera` has `far = 1000` (three.js: 2000), both start at
  position `(0, 0, 5)` (three.js: the origin), and a `RectAreaLight` starts at
  `(0, 1, 0)` (three.js: the origin).
- Raycasting: point and line thresholds, and a point hit's `distance_to_ray`,
  are measured in world space. Sphere tests treat a negative radius as empty.
  Octree subdivision stops if all triangles in an octant have the same
  corners or its bounds round to the parent's box. It also stops splitting
  copies of a full triangle set duplicated across siblings twice in succession.
  This can leave a larger candidate cell. Ray intersection still tests the
  individual triangles.
- Animation: an `AnimationMixer` drives one clip and uses a single
  `time_scale`; `AnimationActionMixer` plays several actions at once with
  weights, fades, cross-fades, warps and additive clips, as the three.js mixer
  does. `Clock()` starts at construction. Keyframe times must be finite
  and strictly increasing. A morph-name track on a parent resolves the name on
  each driven mesh.
- Scene graph: adding a child to its current parent moves it to the end of
  the child list. The existing parent link stays in place, so this operation
  emits no hierarchy events. See the `EventDispatcher` API for event order and
  payloads.
- Helpers are built once from the object's state at construction. `CameraHelper`
  and `PlaneHelper` draw Diff3D's own line sets unless `style=:threejs` is
  passed, and `color=` on a helper draws a single color.
- Controls: `ArcballControls` takes its animation time from the caller
  (`arcball_animation_frame!`), measures fields of view in radians, rejects a
  camera under a transformed `Scene` and input that would collapse the camera,
  and keeps the camera still when inertia starts from a zero-length drag
  (three.js scales and dollies it).
- Loaders: `load_rgbe` decodes with the reference `rgbe.c` scale
  (`mantissa * 2^(e-136)`), about 0.39% darker than three.js. PLY integer colors
  are normalized by their type maximum, and polygons with more than four
  vertices are fan-triangulated. glTF primitives without normals are de-indexed
  with face normals. `load_obj_scene` gives each material its own `Mesh`.
  The JSON parser matches `JSON.parse` except that numbers rounding to infinity,
  unpaired surrogates and invalid UTF-8 are errors.
- SVG: `<symbol>` renders only through `<use>`; percentage lengths resolve
  against the current viewport; crossing or overlapping fill loops are filled
  exactly under the fill rule; and the `<style>` cascade implements a CSS
  subset (unsupported selectors are errors) rather than three.js's class and id
  matching. For `stroke-linejoin="miter-clip"`, Diff3D applies the r186
  clipping fraction symmetrically to left and right turns. Both turns
  retain the three triangles between the segment endpoints and clipped tip.
- Reverse mode: at kinks of `min`, `max`, `abs`, `mod`, `rem` and `hypot`, an
  `ADVar` returns a one-sided derivative; ties of `min` and `max` select the
  first argument.

## Format and platform limits

`alphaHash` is implemented with a hash evaluated in `Float64`, so its per-pixel pattern
differs from a GPU's. `save_gltf` and `save_glb`
write what three.js `GLTFExporter` writes for the scene content Diff3D has and
raise an `ArgumentError` for the rest (for example a `HemisphereLight`, which
glTF cannot represent). WebGPU, TSL node materials, WebXR and audio playback
are outside the package's scope.

## Numeric and differentiation inputs

The mutable scene graph and cameras store `Float64` transforms. Parametric math
types and explicit soft-render inputs support floating-point and differentiated
scalars without requiring those values to be stored in mutable scene objects.
Use `view_matrix_from_params` and `projection_matrix_from_params` for
differentiated camera parameters.

ForwardDiff operates through scalar-type-preserving math and soft rendering.
The built-in reverse engine uses `Float64` primal values and returns `Float64`
gradients. It stores intermediate adjoints with an extended exponent when a
value would overflow or underflow. The generic numerical paths that document
`BigFloat` support can also retain more precision in their arithmetic.

Keep integer face indices and topology fixed when differentiating a soft image.
Discrete changes such as topology, LOD selection, indexing, and hard clipping
are not differentiable operations. At mathematically nonsmooth points, a
selected branch derivative is not a promise of a unique derivative. Loss,
gradient, and optimizer APIs document the objective and parameter representation
they consume.

## Mutation, ownership, and concurrency

- Change a scene hierarchy through `add!` and `remove!`; direct edits to parent
  and child storage can violate its tree invariants. `add!` reparents an existing
  child and rejects cycles.
- Render targets own mutable image/depth buffers. Mutating render functions
  overwrite their target. Copy an output when it must survive another render.
- A soft workspace owns its returned image. A later call using the same
  workspace and dimensions overwrites that image. A workspace's scalar type must
  match the promoted rendering type; use a matching workspace for AD inputs.
- `RenderCache` and soft workspaces retain reusable numeric scratch storage.
  Rendering a replacement scene releases inactive scene/AD references, but does
  not promise that scratch capacity or operating-system memory immediately
  shrinks. Exceptional high-precision numerical paths may allocate.
- Concurrent independent renders use distinct targets, caches, workspaces, and
  mutable scenes. Do not mutate a scene, geometry, material, or texture while a
  render reads it. `render_tiled!` manages its own internal workers; that does
  not make a shared caller-owned cache reentrant.
- Reverse-gradient tapes are task-local. Independent calls can run in separate
  tasks; mutable `ADVar` nodes and externally mutated objective state must not be
  shared between concurrent gradient evaluations.

## Assets and errors

Loaders support their documented format subsets. Unknown required glTF
extensions are errors. Optional extensions can be ignored as permitted by glTF;
applications requiring their effect must check the supported list. The following
list comes directly from the loader's required-extension validator:

```@eval
using Markdown
using Diff3D
Markdown.parse(join(["- `" * name * "`" for name in
                     sort!(collect(Diff3D._GLTF_SUPPORTED_EXTENSIONS))], "\n"))
```

Meshopt geometry compression (`EXT_meshopt_compression` and
`KHR_meshopt_compression`), Draco geometry compression
(`KHR_draco_mesh_compression`) and Basis Universal textures
(`KHR_texture_basisu`) are decoded in Julia. Draco k-d tree point clouds older
than bitstream 2.3 are rejected. Standalone KTX2 loading accepts the documented
uncompressed 2D formats, including ZLIB and Zstandard supercompression, and
Basis Universal ETC1S and UASTC LDR 4x4; it rejects GPU block formats, UASTC HDR,
cube maps, arrays and video.
`load_ktx2` returns the base level. `TextureLoader` and the glTF loader preserve
authored mip levels. ETC1S files with shared selector codebooks and required
glTF extensions for WebP or AVIF are unsupported. See the loader docstrings
for format and orientation rules.

Invalid arguments and unsupported inputs must produce an error rather than a
successful-looking replacement result. Exception types explicitly documented
for an API are part of its contract. Diagnostic wording may become more precise;
applications should not parse error strings as a machine protocol. Numerical
domain and representability limits continue to follow each operation's
documented rules, including deliberate non-finite results where applicable.

## Extension points

Julia fragment callbacks and explicit differentiable setup functions are
supported programmable entry points. Public abstract types identify dispatch
families; subtyping alone does not supply scene collection or renderer
integration. For example, scene light storage accepts built-in light types,
while direct CPU shading can use a custom `light_contribution` method. Internal
renderer dispatch and generated browser JavaScript are not plugin interfaces.

## Platform and validation policy

Diff3D supports Julia 1.13.x only. Both the package and the documentation
environment declare `julia = "~1.13"`. Release validation runs the package and
installed consumer tests on Linux, macOS, and Windows. Reports record the
exact patch version. Browser export is validated with Chromium, Firefox,
and WebKit; a working WebGL context is required. All three engines run on Linux
with software rendering — Chromium through SwiftShader, Firefox and WebKit
through Mesa — and each runs the full rendering-contract suite and the
registered-example sweep. Firefox is not validated on the hosted macOS runners:
they have no GPU, so Firefox falls back to Apple's software OpenGL renderer,
which drops triangles that need clipping and loses geometry from correct WebGL
content, three.js included. The validation harness refuses that renderer.
Firefox on a Mac with a GPU was checked separately on Apple silicon.
Browser engine tests do not certify every device, GPU driver, or vendor browser
build. Release evidence records the exact environments exercised.

Release validation includes normal-compiler correctness/allocation checks,
concurrent rendering, output and gradient oracles, loader failures, resource
lifetimes, and public-API consumer workflows. Performance comparisons state
their hardware, input sizes, accuracy, renderer, and derivative method. They
apply to those measured workloads rather than every scene or platform.
