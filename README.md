# Diff3D.jl

Build a scene in Julia, render it to an image on the CPU, or export it as a
standalone interactive WebGL page. Diff3D also provides a soft rasterizer for
fitting scene parameters to images with automatic differentiation. The scene
API follows three.js r186.

[Stable manual](https://jake-w-liu.github.io/Diff3D.jl/stable/) ·
[Live gallery](https://jake-w-liu.github.io/Diff3D.jl/stable/gallery/) ·
[Development manual](https://jake-w-liu.github.io/Diff3D.jl/dev/) ·
[2.1 release notes](release/2.1/release-notes.md) ·
[Validation results](release/2.1/evidence.md)

## Installation

Diff3D 2.1 requires **Julia 1.13.x**. In the Julia REPL, press `]` and run
`add Diff3D`. Press Backspace to leave package mode. For a local checkout,
run `julia --project=. -e 'using Pkg; Pkg.instantiate()'` from the repository
root and start Julia with `julia --project=. --threads=auto`.

## Render a cube

```julia
using Diff3D

scene = Scene(background = Color3(0.03, 0.04, 0.05))
camera = PerspectiveCamera(fov = pi / 3, aspect = 1.0, near = 0.1, far = 100.0)
camera.position = Vec3(3.0, 2.0, 4.0)

mesh = Mesh(
    BoxGeometry(width = 1.2, height = 1.2, depth = 1.2),
    MeshPhongMaterial(color = Color3(0.2, 0.55, 0.95), shininess = 40.0),
)
add!(scene, mesh)
add!(scene, AmbientLight(color = Color3(0.25, 0.25, 0.25)))
add!(scene, DirectionalLight(color = Color3(1.0, 1.0, 1.0), intensity = 1.5))

target = RenderTarget(512, 512)
cache = RenderCache()
render!(target, scene, camera; shading=:smooth, cache=cache)
save_png("cube.png", srgb_encode(tone_map_aces(target.color)))
```

`target.color` holds linear RGB in a height × width × 3 array. The last line
tone maps the image and converts it to sRGB for display. Reuse the target and
cache across frames. Copy the image first if you need to keep it.

## Explore the same scene in a browser

```julia
cube = WebGLExportCase("cube", "Cube", "Drag to orbit.", scene;
                       camera=camera, tone_mapping=:aces)
save_webgl_html("cube.html", [cube])
```

Open `cube.html` in a browser with WebGL enabled. The file embeds the scene
and viewer. To keep animation clips when importing a GLB, use
`load_glb_asset` and pass the asset's `scene` and `animations` to
`WebGLExportCase`.

## Choose a rendering path

- **CPU images** — `render!` draws meshes, instances, skins, lines, points
  and sprites. Use `render_msaa!` for multisampling. Julia can split opaque
  per-pixel draws across threads. Set `threaded=false` on `render!` if you
  parallelize frames yourself. Give each render its own mutable scene, camera,
  target and cache.
- **Inverse rendering** — `soft_render` takes vertices, triangle indices,
  face colors and a view-projection matrix. Keep topology fixed and preserve
  scalar types for ForwardDiff. The [manual](docs/src/index.md) fits colors
  with Adam and checks derivatives against finite differences.
- **Interactive export** — `save_webgl_html` supports keyframe playback,
  additive animation, built-in materials and custom GLSL ES 1.00 shaders.
  Julia fragment callbacks run on the CPU. Supply both GLSL sources to
  export a `ShaderMaterial`.

To measure a scene after warmup, run the following with the cube above.

```julia
stats = benchmark_render(scene, camera, 512, 512; shading=:smooth)
@show stats.median_s stats.alloc_bytes
```

`alloc_bytes` counts Julia allocations in bytes for the first measured frame.
Deformed geometry and worker tasks can still allocate with a cache.

## Assets and compatibility

Diff3D 2.1 decodes glTF/GLB with Draco, meshopt and Basis Universal data in
Julia. Other loaders include OBJ, STL, PLY, FBX, Collada, USD, 3MF, LDraw,
VRML, SVG, OpenEXR, TIFF and KTX2. Export options include PNG, PDF, EXR,
OBJ, STL, PLY, glTF/GLB and USDZ.

See the [API reference](https://jake-w-liu.github.io/Diff3D.jl/stable/api/)
or type `?render!` in Julia. The [compatibility guide](docs/src/compatibility.md)
covers backend differences, supported formats and ownership rules. For 1.x
projects, start with the [2.0 migration notes](release/2.0/migration.md).

## Examples, tests and documentation

Run these commands from an instantiated checkout. The documentation build
runs the manual examples and generates the live gallery in `docs/build/`.

```sh
julia --project=. examples/example_gallery.jl
julia --project=. -e 'using Pkg; Pkg.test()'
julia --project=docs -e 'using Pkg; Pkg.instantiate()'
julia --project=docs docs/make.jl
```

Open `examples/output/example_gallery.html` or `docs/build/index.html`.
See [testing instructions](test/README.md) for optimized shards, optional
assets and Playwright setup, and the [publication audit](docs/src/audit.md)
for browser and release checks.

The [three.js comparison harness](benchmarks/threejs/README.md) checks
matched outputs before timing them. The [1.0 results](release/1.0/comparison.md)
apply to that version and its recorded environments.

## Contributors

- Codex contributed implementation, debugging, performance work, and verification to the 2.1 audit.

## License

Diff3D.jl is released under the MIT License ([`LICENSE`](LICENSE)). See
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for the notices and license
terms covering code adapted from three.js, earcut, meshoptimizer, opentype.js,
UTIF.js, Draco and Basis Universal.
