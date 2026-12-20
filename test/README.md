# Running tests

`Pkg.test()` runs the complete suite with the normal Julia compiler. It no
longer restarts Julia with optimization disabled. The suite includes allocation
budgets; do not use a low-optimization run as release performance evidence.

```sh
julia --project=. -e 'using Pkg; Pkg.test()'
```

CI splits complete top-level test sets and included regression files into six
shards. To reproduce one shard, pass the same test arguments through `Pkg.test`:

```sh
julia --project=. -e 'using Pkg; Pkg.test(test_args=ARGS)' -- --shard=1/6 --require-optimized --report=/tmp/diff3d-shard.toml
```

Run every index from 1 through 6 to cover the entire suite. List a shard's units
without executing them with `julia --project=. test/runtests.jl --shard=1/6 --list`.
Shard indices are source-specific, so compare reports from the same revision.
The CI coverage job rejects missing/duplicate shards, different test inventories,
failed runs, and disabled optimization or allocation assertions.

Optional reference-model tests use `DIFF3D_THREEJS_MODELS`. Set it to the
`examples/models` directory of a [three.js r186 checkout](https://github.com/mrdoob/three.js/tree/9b4a2ac29c63ccb43fd51c5661f2f873ac2c39b8/examples/models)
to exercise the glTF, LDraw and VRML files. The small [fixtures](fixtures/README.md)
in this repository run without that checkout.

For focused development work, existing regression files can still run directly:

```sh
julia --project=. -e 'include("test/public_contract.jl")'
julia --project=. --threads=4 -e 'include("test/tiled_cache_ownership.jl")'
```

The runner's structural/failure checks are `julia --project=. test/test_runner.jl`
and `python test/test_check_shards.py` (Python 3.11+).

The **Release validation** workflow runs the same complete suite on Julia 1.13
on Linux, macOS, and Windows. Its coverage job requires all 18 native shard
reports, six per platform. The workflow also runs all registered examples
and rendering pixel fixtures in Chromium, Firefox,
and WebKit. These are release gates; routine CI retains Linux and Chromium.

To reproduce a browser check, run
`python -m pip install -r test/requirements-browser.txt` and
`python -m playwright install chromium firefox webkit`. Then run
`python test/browser_rendering.py --browser firefox` (or another listed engine).
Browser logs include the engine version, operating system, GPU renderer,
context settings, and texture limits. Chromium's validation launcher explicitly
uses SwiftShader; these results are software-renderer validation, not GPU
performance measurements.
