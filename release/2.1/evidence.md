# Diff3D 2.1 release evidence

## Native tests and integration

The Windows x86-64 run used [`310173c`](https://github.com/jake-w-liu/Diff3D.jl/commit/310173c8440e5bf0444c35b73b3a5959354bae07),
Julia 1.13.5 and ForwardDiff 1.5.1. The tests used the extra glTF, VRML and
LDraw models from three.js r186. The suite checks the files against its
fixture hashes.

- All six optimized shards passed with allocation checks enabled.
  `test/check_shards.py` verified that the six reports cover all 602 test
  units exactly once. There were 201,304 passing assertions and four
  skips for specific macOS font files.
- The four-thread run passed 163 assertions in `tiled_cache_ownership.jl`,
  `render_cache_lifetimes.jl` and `banded_smooth_render.jl`. This included
  serial image comparisons, error propagation and collection of the old
  scene when switching from threaded rendering to pooled or tiled rendering.
- The installed package passed 38 checks in a temporary consumer environment.
  Chromium, Firefox and WebKit rendered the exported triangle with center
  RGBA (51, 102, 153, 255) and an opaque black corner.
- Documenter built the manual with exported-name checks, doctests and
  warnings treated as errors.
- On ForwardDiff 1.4.6, eight edge-gradient checks initially returned NaN
  for subnormal softness. After the fix all 20 checks passed on that
  version, including both windings and whole-image derivatives. The VRML
  test also distinguishes a missing image from a present unsupported GIF.

All 42 jobs in [release validation on `c711afd`](https://github.com/jake-w-liu/Diff3D.jl/actions/runs/50572231529)
passed. The workflow checked 18 native shard reports across Linux, macOS and
Windows, installed consumers, the pinned three.js comparison and the 108
registered examples in Chromium, Firefox and WebKit on Linux.

## Compressed glTF assets

The reference decoders came from three.js r186
([`9b4a2ac`](https://github.com/mrdoob/three.js/tree/9b4a2ac29c63ccb43fd51c5661f2f873ac2c39b8/examples/jsm/libs))
and ran under Node 24.21.0. The broader comparison used external files
and generated test data. A smaller set is checked into the package.

- Draco matched on 422 files. Comparisons covered point counts, face indices,
  attribute headers and Float32 attribute values including signed zero. There
  were 26 models from google/draco and three.js, plus 396 generated files
  across encoder speeds 0–10, mesh and point cloud modes, seams, open and
  non-manifold meshes, integer attributes and multiple quantization settings.
- Basis Universal matched the RGBA32 reference for all 212 images in 72 files,
  including ETC1S, UASTC, alpha, partial blocks and mip chains. The corpus
  includes 1,024 random blocks for each of the 19 UASTC modes. A separate
  public-loader comparison passed 712 checks on the same files, accounting
  for the texture coordinate convention.
- The public loaders passed 325 additional checks on `CarbonFrameBike.glb`,
  `coffeemat.glb`, `facecap.glb`, `Box_Draco.glb`, `BoxMetaDraco.gltf` and
  two KTX2 textures. The 316 Draco primitive bounds matched their accessor
  bounds within 0.2% of the longest box dimension.
- [Compressed asset tests](../../test/compressed_assets.jl) retain 13 Draco
  and four Basis files with reference SHA-256 digests. Of 680 mutations,
  some still decode. No mutation raised an exception outside
  `ArgumentError` and `ErrorException`.

The samples do not establish coverage of every pre-2.2 Draco texture-coordinate
or multi-parallelogram predictor. See the [format limits](../../docs/src/compatibility.md)
for unsupported inputs.

## Browser export

The full local rendering run passed 76 cases in Chromium 153.0.8010.12
with Playwright 1.63.0 and SwiftShader on Windows. It covered instancing
fallback, animated transforms, displaced skins and morphs, shadows and
context restoration. The `user_content` fixture also passed in Firefox
and WebKit. It checks custom shader inputs, per-axis normal scales,
isolation of animated cases, additive clips and recovery from a context lost
during shader setup. One Windows WebKit run missed repeated context-loss
events. A separate three-cycle probe and the full fixture rerun passed.

[Player tests](../../test/web_posed_animation.jl) ran the exported JavaScript
under Node and compared additive playback with Julia's `AnimationActionMixer`.

## Measurements

Decoder tests ran sequentially on an Intel Core Ultra 7 265K with one Julia
thread and no other Diff3D job running. Other applications shared the machine.
Times are the minimum of repeated warmed calls over four seconds per file.
They exclude reading files and converting textures into Julia Float64 arrays.
Julia allocation figures count bytes per warmed call in decimal MB.

| Input | Julia ms | Julia MB | WebAssembly ms |
| --- | ---: | ---: | ---: |
| three.js `bunny.drc` | 2.798 | 5.20 | 3.376 |
| Draco `bunny_gltf.drc` | 11.732 | 12.64 | 11.929 |
| Draco `car.drc` | 0.015 | 0.09 | 0.066 |
| ETC1S 512×512 | 0.614 | 1.01 | 0.968 |
| UASTC 512×512 | 1.856 | 1.05 | 1.681 |

The WebAssembly mesh timings stop before copying attributes to JavaScript.
The texture timings include the first mip level only. ETC1S produced RGB
in Julia and RGBA in WebAssembly. These measurements describe the specific
decoder calls and do not predict end-to-end loading time.

Separate warmed probes during the audit measured the following changes.

- Flattening 6,000 `Vec3` shader uniforms went from 433 MB to 0.42 MB allocated.
- Displacing 66,049 vertices went from 11.63 MB to 1.59 MB allocated with
  bounds checks enabled. The output positions still need their own buffer.
- The median of 50 calls to decode the 512×512 UASTC sample to RGBA fell
  from 2.745 ms to 1.904 ms. The original and revised decoders returned
  identical bytes.

The [pinned comparison](../../benchmarks/threejs/README.md) passed in both
execution orders on the clean Windows checkout with Node 24.21.0, three.js
0.186.0, esbuild 0.28.2 and Chromium. The summary verified 42 raw files and
covered 32 numerical records and 18 browser comparisons. These local checks
use different runtime versions from the Linux comparison workflow.

## Final audit probes

Additional Windows probes used Julia 1.13.5 on the same machine. The table
compares warmed heap allocations in bytes before and after the corresponding
fixes in the 2.1 development tree. It measures individual calls. It excludes
compilation and does not measure peak process memory.

| Operation | Before | After |
| --- | ---: | ---: |
| Reverse SSIM gradient, 32×32 RGB, 7×7 windows | 175,845,108 | 320,291 |
| Split nine coincident triangles from level 10 | 8,111,696 | 2,816 |
| Split nine distinct overlapping triangles from level 10 | 6,961,728 | 10,976 |
| Write uncompressed 1024×1024 RGBA Float32 EXR | 67,925,639 | 17,001,767 |
| Reject a mismatched glTF color count | 96,023,799 | 23,664 |
| Decode an unknown-size Zstandard frame with 4 MiB of metadata | 8,405,628 | 18,005 |

The [SSIM tests](../../test/audit3_differentiable.jl) compare gradients
with ForwardDiff and finite differences for each input and both together.
Additional directional and input-reuse checks passed with ForwardDiff
0.10.39 and 1.5.1. The octree probe returned all nine candidates and the
same nearest hit. The EXR output matched the previous bytes for six
compression and sample-type combinations.

For 64 textured planes with `depth_func=:always` at 64×64, warmed flat,
serial smooth and pooled frames each went from 16,384 to zero allocated
bytes. Smooth rendering on four threads went from 68,432 to 2,896 bytes,
and four-tile rendering from 88,432 to 6,512. The probe reused targets
and caches, warmed up twice and took the minimum of nine samples. Other
Julia jobs shared the host. These measurements provide no timing guarantee.

Chromium, Firefox and WebKit reproduced the expected skinning transforms
for four rig hierarchies at four playback times, including after forced
context loss. This probe checked transform state and WebGL errors.
It did not measure physical GPU performance.
