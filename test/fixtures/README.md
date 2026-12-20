# Test fixtures

- `AllHalfValues.exr` — from the openexr-images repository
  (AcademySoftwareFoundation/openexr-images, BSD-3-Clause). A 256x256 PIZ-
  compressed EXR whose RGB pixels enumerate every 16-bit half value, used as
  exact decoder-independent ground truth for the EXR PIZ decoder.
- `compressed/` contains Draco and Basis Universal samples. The
  [reference digests](compressed/reference.toml) describe their provenance.
  [Compressed asset tests](../compressed_assets.jl) compare the decoded bytes
  with the output of the three.js r186 WebAssembly decoders.
- The `*_r186.json` files record reference results from three.js for scene
  structure, LDraw, animation, curves and other assets. The
  [test instructions](../README.md) explain how to enable additional models.
- Julia fixture files build small inputs for tests such as skin binding,
  animated views and packed grayscale PNG decoding.
