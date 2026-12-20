# Diff3D.jl 2.1.0

Diff3D 2.1 loads glTF scenes with Draco, meshopt and Basis Universal data.
The standalone viewer can play additive clips and run custom WebGL shaders.
The CPU renderer can split opaque draws across several threads. Exported
2.0 names and signatures still work.

## Compatibility

- Diff3D 2.1 requires Julia 1.13.x. On Julia 1.10 to 1.12 the package manager
  keeps 2.0.0.
- Some rendered pixels change where 2.0 departed from three.js: normal-map
  tangent frames, `geometryRoughness`, lit wireframes, `MeshDepthMaterial`,
  environment maps on Basic, Lambert and Phong materials, light maps, and fog
  in the exported viewer. See [Behavior changes](../../CHANGELOG.md#behavior-changes).

## Added

- glTF Draco geometry (`KHR_draco_mesh_compression`), meshopt buffers and Basis
  Universal textures (`KHR_texture_basisu`, ETC1S and UASTC LDR 4x4), all
  decoded in Julia. `load_ktx2` reads the base image. `TextureLoader` and the
  glTF loader preserve authored mip levels.
- Loaders for FBX, Collada, USD, 3MF, AMF, VTK, LWO, 3DS, KMZ, MD2, MDD, BVH,
  PDB, VOX, G-code, LDraw, VRML, TIFF, KTX, Ultra HDR and more OpenEXR variants.
  New exporters include `save_usdz` and `save_exr`.
- SVG `miter-clip` joins for imported paths and generated stroke meshes.
- Browser export of `ShaderMaterial` GLSL with uniforms, textures and custom
  attributes, additive animation clips, displacement maps on skinned, morphed
  and instanced meshes, and per-axis normal scales.
- three.js material state, `ShadowMaterial`, `MeshDistanceMaterial`, bump,
  displacement and light maps, scene environments and backgrounds, four more
  tone mappings, spherical-harmonic light probes, and shadows from lines and
  points.
- Animation groups, name-based track binding, Bezier tracks, multi-action
  mixing, `ArcballControls`, `CCDIKSolver`, marching cubes, mesh modifiers,
  octrees, convex hulls and noise.

## Faster

- The first `render!` after `using Diff3D` compiles only what the scene draws,
  and the common materials are precompiled.
- With multiple Julia threads, `render!` splits eligible opaque per-pixel
  draws into row bands. Set `threaded=false` to force a serial pass.
- The renderer reuses per-instance materials across displaced draws and
  releases worker references when switching renderers. Custom shader export
  flattens uniform arrays in one pass.
- Reverse-mode SSIM reuses gradient storage across overlapping windows.
  EXR export writes encoded blocks directly to disk, and glTF checks
  accessor types and counts before allocating attribute arrays.

## Correctness fixes

- Threaded rendering keeps triangles near row boundaries when large
  translations cancel. Octrees limit redundant splits of overlapping faces.
- Automatic soft-render workspaces handle Float32 parameters with Float64
  settings. A resized face list can no longer overrun a flat color vector.
  Constant images keep their zero and unit tests in reverse mode.
- The viewer follows animated parents of detached rigs and updates every
  skin sharing a skeleton. Controls handle coincident touches and a mixer
  can retry after a rejected keyframe without reusing failed weights.

See the [validation results](evidence.md) for workloads and measurements.

## Not included

The loaders exclude Draco k-d tree point clouds older than bitstream 2.3,
shared ETC1S selector codebooks, GPU block formats in KTX2, UASTC HDR and
required WebP or AVIF extensions in glTF. WebGPU, TSL node materials, WebXR
and audio playback are outside the package scope. The
[compatibility contract](../../docs/src/compatibility.md) describes the
supported subset and differences from three.js.
