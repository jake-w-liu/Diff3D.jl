# Diff3D 2.1 release evidence

This file records observed results for the 2.1.0 candidate. A planned command
is not a passed check; results still to come are marked *pending*.

## Compressed glTF assets

The Draco and Basis Universal decoders (`src/draco.jl`,
`src/basis_universal.jl`) were compared with the WebAssembly decoders three.js
r186 ships (`examples/jsm/libs/draco`, `examples/jsm/libs/basis`), run under
Node 24:

- Draco: 422 files, 0 differences in point counts, face indices, attribute
  headers or attribute values (compared as 32-bit floats, signed zeros
  included). 26 files come from `google/draco` and three.js, with bitstreams 1.1
  to 2.3; 396 were made with the `draco3d` encoder at speeds 0 to 10 in both
  mesh encodings and both point cloud encodings, with attribute seams, open and
  non-manifold meshes, integer attributes and several quantizations.
- Basis Universal: 72 files, 212 images, 0 differing bytes against the RGBA32
  target. They cover ETC1S and UASTC with and without alpha, mip chains, sizes
  that are not multiples of four, and 1024 random blocks for each of the 19
  UASTC modes.
- `test/compressed_assets.jl` keeps 13 Draco and 4 Basis files with the SHA-256
  of the reference output, and decodes 40 corrupted variants of each, which
  raise `ArgumentError` or `ErrorException` and nothing else.
- Public loaders: `CarbonFrameBike.glb` (314 Draco primitives, 11 KTX2 images),
  `coffeemat.glb`, `facecap.glb`, `Box_Draco.glb` and `BoxMetaDraco.gltf` load,
  and every Draco primitive's bounds match its accessor's `min` and `max`.

Not covered by a reference file: the Draco texture-coordinate and
multi-parallelogram schemes of bitstreams before 2.2 beyond what the samples
above use.

## Browser export

Headless Chromium (SwiftShader) on Windows showed the expected pixels and no
console error for `ShaderMaterial` uniforms, textures and custom attributes, an
additive clip, and per-axis normal scales against equivalent normal maps. The
`user_content` fixture of `test/browser_rendering.py` keeps these checks and adds
instanced shaders, displaced morphed and skinned meshes and recovery from a lost
context: *pending*.

`test/web_posed_animation.jl` runs the exported player's functions under Node
and compares additive clips with `AnimationActionMixer` to 1e-9.

## Suite

- Full optimized suite, Windows x86_64, Julia 1.13.5, six shards: *pending*.
- Release validation workflow (Linux, macOS, Windows; Chromium, Firefox,
  WebKit; installed consumers; pinned three.js comparison): *pending*.

## Decoder timings

*Pending*: measured with no other Diff3D process running.
