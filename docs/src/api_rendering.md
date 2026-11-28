# Rendering, Objects and Raycasting

Render targets, CPU rasterization, post-processing, instanced, skinned, line, point and sprite objects, LOD, layers and raycasting.

```@autodocs
Modules = [Diff3D]
Private = false
Pages = ["src/rasterizer.jl", "src/renderer_extra.jl", "src/objects.jl", "src/raycaster.jl"]
```

## Copying in Place

`copy!` is the Base function; Diff3D adds methods for scene nodes, geometries
and other mutable values (three.js `copy`). [`clone`](@ref) returns a new copy.

```@docs
Base.copy!
```
