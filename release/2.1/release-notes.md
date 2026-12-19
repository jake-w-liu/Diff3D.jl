# Diff3D.jl 2.1.0

Diff3D 2.1 adds most of the three.js r186 example loaders, exporters, controls,
addons and core members that 2.0 lacked, decodes every geometry and texture
compression three.js's glTF loader supports, closes the gaps in the browser
export, and renders opaque meshes on several threads. Exported 2.0 names and
signatures still work.

## Compatibility

- Diff3D 2.1 requires Julia 1.13.x. On Julia 1.10 to 1.12 the package manager
  keeps 2.0.0.
- Some rendered pixels change where 2.0 departed from three.js: normal-map
  tangent frames, `geometryRoughness`, lit wireframes, `MeshDepthMaterial`,
  environment maps on Basic, Lambert and Phong materials, light maps, and fog
  in the exported viewer. `CHANGELOG.md` lists them under *Behavior changes*.

## Added

- glTF Draco geometry (`KHR_draco_mesh_compression`), meshopt buffers and Basis
  Universal textures (`KHR_texture_basisu`, ETC1S and UASTC LDR 4x4), all
  decoded in Julia. `load_ktx2` and `TextureLoader` read Basis files too.
- Loaders for FBX, Collada, USD, 3MF, AMF, VTK, LWO, 3DS, KMZ, MD2, MDD, BVH,
  PDB, VOX, G-code, LDraw, VRML, TIFF, KTX, Ultra HDR and more OpenEXR variants;
  `save_usdz` and `save_exr`.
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
- With more than one Julia thread, `render!` draws opaque meshes in row bands
  with images identical to a serial pass.
- Cached frames allocate nothing for the built-in materials.

## Not included

Draco k-d tree point clouds older than bitstream 2.3, GPU block-compressed
textures (BC, ETC, ASTC), UASTC HDR, WebGPU, TSL node materials, WebXR and audio
playback. `docs/src/compatibility.md` lists the supported subset and the
deliberate differences from three.js.
