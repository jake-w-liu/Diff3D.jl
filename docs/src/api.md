# API Reference

These pages are generated from Julia docstrings. Every exported public name is
documented and checked by Documenter.

## Subsystem Map

- Math: vectors, matrices, quaternions, Euler rotations, rays, planes,
  triangles, bounds, and frustums.
- Scene graph: objects, groups, meshes, lines, points, sprites, LODs, layers,
  skeletons, and instancing.
- Cameras: perspective, orthographic, stereo, cube, and array cameras.
- Geometry: buffer attributes, primitive generators, polyhedra, lathe/tube,
  shape/extrude, capsule, wireframe, edge, draw group, and morph helpers;
  curves, paths and shapes; in-place transforms.
- Materials and lights: unlit, Lambert, Phong, PBR-style, physical, toon,
  matcap, normal, depth, sprite, line, point, shader materials, common light
  types, IES profiles, and shadows.
- Rendering: render targets, threaded CPU rasterization, tiled/pooled/MSAA rendering,
  post-processing, tone mapping, color-space conversion, and WebGL export.
- Controls and animation include orbit, trackball and arcball controls,
  name-based track binding, animation groups, action mixing and additive clips.
- Differentiable rendering: soft rasterization, losses, finite-difference
  checks, reverse-mode scalar AD helpers, and inverse rendering optimizers.
- Utilities and modifiers: buffer-geometry, scene, camera and skeleton
  utilities; lookup tables, noise and surface sampling; tessellation, edge
  splitting and simplification; marching cubes, lofting, box selection and
  CCD inverse kinematics.
- Image loaders cover PNG, JPEG, TGA, DDS, TIFF, HDR, Ultra HDR, EXR, KTX
  and KTX2. Scene and mesh formats include glTF/GLB, OBJ/MTL, STL, PLY, PCD,
  VTK, FBX, Collada, USD, 3MF, AMF, 3DS, LDraw, VRML and SVG. Exporters include
  EXR, STL, OBJ, PLY, glTF/GLB and USDZ. See [Assets and errors](@ref) for
  Draco, meshopt and Basis Universal support.

## Reference Pages

- [Math, Scene Graph and Cameras](api_math.md)
- [Math Operations](api_math_operations.md)
- [Geometry](api_geometry.md)
- [Utilities and Modifiers](api_utilities.md)
- [Materials, Textures and Lights](api_materials.md)
- [Rendering, Objects and Raycasting](api_rendering.md)
- [Controls, Animation and Helpers](api_animation.md)
- [Differentiable Rendering](api_differentiable.md)
- [Image I/O, Loaders and WebGL Export](api_io.md)

## Module and Shared Names

```@autodocs
Modules = [Diff3D]
Private = false
Pages = ["src/Diff3D.jl", "src/docs.jl"]
```
