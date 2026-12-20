# Publication Audit

Run these commands from a checkout with Julia 1.13.x, Python 3.11 or newer
and Node.js available. See the [2.1 validation record](https://github.com/jake-w-liu/Diff3D.jl/blob/main/release/2.1/evidence.md)
for the environments, fixtures, measurements and limits of the reported runs.

## Native tests and manual

```sh
julia --project=. -e 'using Pkg; Pkg.instantiate(); Pkg.test()'
julia --project=docs -e 'using Pkg; Pkg.instantiate()'
julia --project=docs docs/make.jl
python test/check_no_local_paths.py
```

Keep compiler optimizations and allocation checks enabled. The manual build
runs the examples, checks all exported names, generates the [Example Gallery](@ref)
and treats warnings as errors. Inspect `docs/build/index.html` locally.
The [test guide](https://github.com/jake-w-liu/Diff3D.jl/blob/main/test/README.md)
explains shard reports, optional three.js fixtures and concurrent rendering.

## Browser checks

Use the pinned Playwright version in a Python environment. On Linux, add
`--with-deps` after `install` if browser system libraries are missing.

```sh
python -m pip install -r test/requirements-browser.txt
python -m playwright install chromium
julia --project=. examples/example_gallery.jl
python examples/browser_webgl_smoke.py examples/output/example_gallery.html
python test/browser_rendering.py --browser chromium
python examples/verify_examples_registry.py --browser chromium
```

The smoke test checks a generated page. The pixel suite exercises rendering
behavior, shader setup, animation and context restoration. The registry
sweep regenerates and opens every example whose status is beyond planning.
Check the logged renderer and WebGL capabilities when comparing results.

## Release checks

- Routine CI runs six optimized native shards on Linux and checks Chromium.
  Release validation requires all 18 native shard reports from Linux, macOS
  and Windows on the same commit. It also runs installed-package checks on
  each platform, browser tests in Chromium, Firefox and WebKit on Linux, and
  the [pinned comparison](https://github.com/jake-w-liu/Diff3D.jl/blob/main/benchmarks/threejs/README.md).
  See [Platform and validation policy](@ref) for software renderer limits.
- Keep the MIT license in the package root and the root manifest untracked.
  The published-tree check scans tracked files and evidence archives for
  local machine paths.
- Match the package version, tag, validated commit and registered Git tree.
  The documentation workflow deploys pushes to `main` under `dev/`. A version
  tag builds the versioned manual and updates the `stable/` link.
