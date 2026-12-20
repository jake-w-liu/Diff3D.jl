# Diff3D.jl

Diff3D.jl is a Julia-native 3D graphics and differentiable rendering package with
an API shaped after three.js. It includes a CPU rasterizer, soft differentiable
rasterization, scene graph primitives, geometry generators, materials, lights,
animation controls, loaders, and self-contained WebGL HTML export.

## Status

The [2.1 release notes](release/2.1/release-notes.md) describe the new
loaders, browser features and threaded renderer. The
[validation results](release/2.1/evidence.md) record the tested revisions,
platforms and remaining limits.

The [2.x compatibility contract](docs/src/compatibility.md) defines the stable
public API, the supported behavior of each rendering backend, the deliberate
differences from three.js r186 and the features not yet implemented. Version 2.0
changed defaults, vertex orders and color spaces to follow three.js; the
[migration notes](release/2.0/migration.md) list every change. Use the
documentation for the package version you install.

The [comparison with three.js measured for version 1.0](release/1.0/comparison.md)
records native gradient timings, browser frames, startup and artifact sizes from two matched
runs — a Linux runner with software rendering and a macOS host with a hardware
GPU — including both execution orders and the raw evidence. Diff3D's advantages
in those fixtures are Julia differentiation at larger parameter counts and
smaller compressed standalone exports. Three.js had the lower browser-frame
median in all 18 measurements of both runs; these results do not establish
general rendering superiority for either engine.

## Installation

Diff3D requires Julia 1.13.x. With Juliaup, launch it with `julia +1.13`.

Install the registered package with:

```julia
using Pkg
Pkg.add("Diff3D")
using Diff3D
```

To use a local development checkout, use:

```julia
using Pkg
Pkg.develop(path = "path/to/Diff3D.jl")
using Diff3D
```

## Quick Start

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
render!(target, scene, camera)
save_png("cube.png", target.color)
```

## Core Features

- Scene graph: `Object3D`, `Scene`, `Group`, `Mesh`, `LineObject`,
  `PointsObject`, `Sprite`, `LOD`, layers, skeletons, and instancing.
- Math: `Vec2`, `Vec3`, `Vec4`, `Mat3`, `Mat4`, `Quaternion`, `Euler`,
  bounding volumes, rays, planes, frustums, and interpolation helpers.
- Geometry: boxes, spheres, planes, cylinders, cones, torus variants,
  polyhedra, lathe/tube/extrude/shape/capsule geometries, wireframes, edges,
  the `Curve`/`Path`/`Shape` hierarchy, and in-place transforms.
- Materials and lighting: basic, Lambert, Phong, standard/PBR, physical, toon,
  matcap, normal, depth, line, point, sprite, shader materials, common light
  types, IES profiles, and shadow maps.
- Rendering: CPU rasterization, smooth/flat shading, texture maps, clipping,
  scissor, logarithmic depth, MSAA, tiled rendering, post-processing passes, and
  self-contained WebGL HTML export.
- Differentiable workflows: ForwardDiff-compatible soft rendering, image loss
  functions, numerical/reverse gradients, and inverse-rendering optimizers.
- I/O and loaders: PPM/PNG/PDF output; PNG, JPEG, HDR, EXR and KTX2 decoding;
  OBJ/MTL/STL/PLY/XYZ, glTF/GLB, SVG and typeface loading; STL, OBJ, PLY and
  glTF writing; and base64/DEFLATE helpers.

## Documentation

Julia help mode is available for every exported public name:

```julia
?RenderTarget
?render!
?save_webgl_html
```

Full documentation is available on GitHub Pages:

```text
https://jake-w-liu.github.io/Diff3D.jl/stable/
```

The example gallery is published inside the docs at:

```text
https://jake-w-liu.github.io/Diff3D.jl/stable/gallery/
```

A Documenter.jl scaffold is provided in `docs/`. To build it locally:

```julia
using Pkg
Pkg.activate("docs")
Pkg.instantiate()
include("docs/make.jl")
```

The documentation environment refers to this checkout by a relative path, so it
needs no development path of its own. Build it with Julia 1.13.

After a successful build, open the local documentation at:

```text
docs/build/index.html
```

## Examples

Browser verification requires Python 3.11 or newer, Playwright, and its
Chromium browser. The commands below use `python`; substitute `python3` when
that is the name of your Python 3.11+ executable. Install the browser tooling
once from the repository root:

```powershell
python -m pip install playwright
python -m playwright install chromium
```

On a Linux host that also needs Chromium's system libraries, use
`python -m playwright install --with-deps chromium`, as CI does.

Generate an interactive WebGL showcase:

```powershell
julia --project=. examples/live_webgl_showcase.jl
python examples/browser_webgl_smoke.py examples/output/live_webgl_showcase.html
```

Generate the example gallery with the animated robot and playback speed control:

```powershell
julia --project=. examples/example_gallery.jl
python examples/browser_webgl_smoke.py examples/output/example_gallery.html
```

The example parity registry is maintained in
`examples/examples_registry.toml`. Generated HTML outputs live under
`examples/output/` and are ignored by git.

Run the full registered example generation and browser-smoke sweep:

```powershell
python examples/verify_examples_registry.py
```

## Verification

Run the Julia test suite:

```powershell
julia --project=. -e 'using Pkg; Pkg.test()'
```

Run API documentation coverage:

```powershell
julia --project=. -e 'using Diff3D; has_doc(m,n) = isdefined(Base.Docs,:hasdoc) ? getfield(Base.Docs,:hasdoc)(m,n) : haskey(Base.Docs.meta(m),Base.Docs.Binding(m,n)); missing = [n for n in names(Diff3D) if isdefined(Diff3D,n) && !has_doc(Diff3D,n)]; @show missing'
```

Run the browser smoke test for a generated HTML export:

```powershell
python examples/browser_webgl_smoke.py examples/output/live_webgl_showcase.html
```

Run browser verification for every non-planned parity registry entry:

```powershell
python examples/verify_examples_registry.py
```

## Contributors

- Codex contributed implementation, debugging, performance work, and verification to the 2.1 audit.

## License

Diff3D.jl is released under the MIT License ([`LICENSE`](LICENSE)). See
[`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) for the notices and license
terms covering code adapted from three.js, earcut, meshoptimizer, opentype.js,
UTIF.js, Draco and Basis Universal.
