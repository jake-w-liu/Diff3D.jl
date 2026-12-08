using Test, Diff3D, SHA

# LDraw and VRML loaders (three.js r186 examples/jsm/loaders/LDrawLoader.js and
# VRMLLoader.js).
#
# LDraw oracle: LDrawLoader r186 run under Node 26 (with
# setConditionalLineMaterial(LDrawConditionalLineMaterial), a stub `fetch`
# serving the case's files and `parse()` or `load()` as the case says) on the
# cases in fixtures/ldraw_r186.json. For every object the fixture keeps what
# three.js built: the group names, userData and transforms, and for each mesh
# and line object its vertex count, draw groups, material names and colours,
# and the first 16 hex digits of the SHA-256 of its Float32 positions and
# normals (the vertices its groups draw). "error" cases are those where
# three.js rejects the load.
#
# Visual check (128 x 128, headless Chromium with SwiftShader, three.js r186
# LDrawLoader beside parse_ldraw of the same four-brick model, one directional
# light, conditional lines hidden): worst channel difference out of 255 per
# pixel, render! (:smooth) against three.js without antialiasing, and the
# save_webgl_html viewer (an antialiased context) against three.js with it.
#   faces only:      render! 201 (mean 3.1), viewer 0
#   faces and edges: render! 255 (mean 7.0), viewer 0
# render!'s differences are where the transparent brick covers other surfaces
# (render! blends in linear light, WebGL in the 8-bit sRGB canvas: the brick
# at opacity 0.502 over the quad drawn (201, 1, 201) gives red 147 against
# three.js's 101) and along edge lines, which render! rasterizes differently.

const _LDV_FIXTURE = Diff3D._json_parse(read(joinpath(@__DIR__, "fixtures", "ldraw_r186.json")))

# Every call either returns or throws an ArgumentError.
function _ldv_returns_or_argument_error(f)
    try
        f()
        return true
    catch err
        err isa ArgumentError && return true
        @info "non-ArgumentError" typeof(err) sprint(showerror, err)
        return false
    end
end

function _ldv_parse(spec; kw...)
    files = Dict{String,String}(String(k) => String(v) for (k, v) in get(spec, "files", Dict{String,Any}()))
    prefix = String(get(spec, "library", ""))
    lib = url -> get(files, prefix * url, nothing)
    fm = Dict{String,String}(String(k) => String(v) for (k, v) in get(spec, "fileMap", Dict{String,Any}()))
    smooth = get(spec, "smooth", true) != false
    if get(spec, "mode", "parse") == "load"
        url = String(spec["url"])
        return Diff3D.parse_ldraw(files[url]; library=lib, file_map=fm, smooth_normals=smooth,
                                  default_materials=true, file_name=url, kw...)
    end
    return Diff3D.parse_ldraw(String(spec["main"]); library=lib, file_map=fm, smooth_normals=smooth, kw...)
end

# JSON.stringify writes -0 as 0, so the oracle digests hash +0 for both zeros.
_ldv_sha16(v::Vector{Float64}) = bytes2hex(sha256(reinterpret(UInt8, Float32.(v .+ 0.0))))[1:16]
_ldv_sha16d(v::Vector{Float64}) = bytes2hex(sha256(reinterpret(UInt8, v)))[1:16]

# The objects three.js draws for one of its objects: the object, or the
# children of the Group Diff3D makes for a material array.
_ldv_parts(obj, nmat) = nmat > 1 ? obj.children : [obj]

function _ldv_check_object(path, want, obj)
    nmat = length(want["m"])
    parts = _ldv_parts(obj, nmat)
    ok = length(parts) == nmat
    ok || return (println("$path: $(length(parts)) parts, three.js $nmat"); false)
    kind = want["t"]
    for p in parts
        ok &= kind == "M" ? p isa Mesh : p isa LineSegments
    end
    pos = reduce(vcat, [p.geometry.positions for p in parts])
    ok &= length(pos) == 3 * Int(want["n"]) && _ldv_sha16(pos) == want["ps"]
    if kind == "M"
        ok &= _ldv_sha16(reduce(vcat, [p.geometry.normals for p in parts])) == want["ns"]
    end
    # the draw groups: (first vertex, count), one object each
    start = 0
    for (k, p) in enumerate(parts)
        n = length(p.geometry.positions) ÷ 3
        nmat > 1 && (ok &= [start, n] == Int.(want["gr"][k]))
        start += n
        m = want["m"][k]
        if m === nothing
            # three.js leaves a conditional line of a missing colour without a material
            ok &= p.material.color == Color3(1.0, 0.0, 1.0) && material_state(p.material).name == "__DEFAULT"
        else
            c = p.material.color
            ok &= material_state(p.material).name == m[1] &&
                  maximum(abs.([c.r, c.g, c.b] .- Float64.(m[2]))) < 1e-11 && p.material.opacity == m[3]
        end
    end
    ok || println("$path: object differs from three.js")
    return ok
end

function _ldv_check_group(path, want, g)
    ok = g isa Group && g.name == want["g"]
    ok || return (println("$path: not the group $(repr(want["g"]))"); false)
    ud = object_user_data(g)
    for (k, v) in want["u"]
        x = v isa Vector ? String.(v) : v isa Float64 ? Int(v) : v
        isequal(get(ud, k, :absent), x) || (println("$path: userData[$k] = $(repr(get(ud, k, :absent))), three.js $(repr(x))"); ok = false)
    end
    ok &= length(ud) == length(want["u"])
    # three.js's rotation as a matrix, against the group's matrix
    ref = Group(; name="")
    ref.position = Vec3(Float64.(want["p"])...)
    ref.rotation = Euler(Float64.(want["r"])...)
    ref.scale = Vec3(Float64.(want["s"])...)
    d = maximum(abs.(collect(compute_local_matrix(g).e) .- collect(compute_local_matrix(ref).e)))
    d < 1e-9 || (println("$path: transform differs by $d"); ok = false)
    kids = want["c"]
    length(kids) == length(g.children) || return (println("$path: $(length(g.children)) children, three.js $(length(kids))"); false)
    for (k, (w, c)) in enumerate(zip(kids, g.children))
        ok &= haskey(w, "g") ? _ldv_check_group("$path/$k", w, c) : _ldv_check_object("$path/$k", w, c)
    end
    return ok
end

# Drop three.js's conditional lines from an oracle tree (Diff3D leaves them out
# unless `conditional_lines=true`).
function _ldv_without_conditional(want)
    haskey(want, "g") || return want
    out = copy(want)
    out["c"] = Any[_ldv_without_conditional(c) for c in want["c"] if !(haskey(c, "t") && c["t"] == "C")]
    return out
end

@testset "LDrawLoader: hand-written models match three.js r186" begin
    for (name, spec) in sort(collect(_LDV_FIXTURE["cases"]); by=first)
        want = _LDV_FIXTURE["oracle"][name]
        if haskey(want, "error")
            # three.js rejects these loads: an unknown line type (LDrawLoader.js:
            # 1043), a malformed !COLOUR (:2290-2380), a sub-file that cannot be
            # fetched (:632) referenced from the parsed file or one of its
            # primitives, and an embedded file that fails to parse (setData,
            # :1108, runs while the MPD is parsed).
            @test_throws ArgumentError _ldv_parse(spec)
            continue
        end
        for conditional in (true, false)
            asset = _ldv_parse(spec; conditional_lines=conditional)
            tree = conditional ? want["tree"] : _ldv_without_conditional(want["tree"])
            @test _ldv_check_group(name, tree, asset.scene) || (println("case $name, conditional=$conditional"); false)
            # loader.materials: the library in definition order
            lib = want["lib"]
            @test length(asset.materials) == length(lib) == length(asset.edge_materials) == length(asset.codes)
            for (m, code, x) in zip(asset.materials, asset.codes, lib)
                c = m.color
                e = m.emissive
                @test material_state(m).name == x[1] && isequal(code, x[2]) &&
                      maximum(abs.([c.r, c.g, c.b] .- Float64.(x[3]))) < 1e-11 &&
                      maximum(abs.([e.r, e.g, e.b] .- Float64.(x[4]))) < 1e-11 &&
                      m.roughness == x[5] && m.metalness == x[6] && m.opacity == x[7] && m.transparent == x[8]
            end
            # console.warn messages ("Error: " is the prefix of a warned Error)
            @test asset.warnings == [replace(String(w), "Error: " => "") for w in want["warn"]]
        end
    end
end

@testset "LDrawLoader: materials, finishes and fields" begin
    spec = _LDV_FIXTURE["cases"]["c03_colours"]
    asset = _ldv_parse(spec)
    byname = Dict(material_state(m).name => m for m in asset.materials)
    # parseColorMetaDirective (LDrawLoader.js:2390-2440): finishes and flags
    for (name, rough, metal) in (("Red", 0.3, 0.0), ("Chrome", 0.0, 1.0), ("Pearl", 0.3, 0.25),
                                 ("Rub", 0.9, 0.0), ("MM", 0.8, 0.4), ("Met", 0.2, 0.85))
        m = byname[name]
        @test m.roughness == rough && m.metalness == metal
        @test material_state(m).polygon_offset && material_state(m).polygon_offset_factor == 1.0
    end
    trans = byname["TransClear"]                     # ALPHA 128: 128/255
    @test trans.transparent && trans.opacity == 128 / 255 && !trans.depth_write
    @test !byname["Red"].transparent && byname["Red"].depth_write
    # LUMINANCE 15: emissive = colour * 15/255 (LDrawLoader.js:2448-2452)
    glow = byname["Glow"]
    @test glow.emissive.r ≈ glow.color.r * 15 / 255 atol = 1e-15
    # The edge material of each colour (edgeMaterialCache)
    k = findfirst(==("4"), asset.codes)
    @test material_state(asset.edge_materials[k]).name == "Red - Edge"
    @test asset.edge_materials[k].color.r ≈ Diff3D.color_convert_srgb_to_linear(Color3(0x33 / 255, 0, 0)).r
    # A direct colour (0x2RRGGBB) joins the library once, under code -1.
    @test count(==("-1"), asset.codes) == 1
    # Uncertified faces at the root are drawn from both sides; faces copied
    # from sub-files lose that flag in LDrawParsedCache.cloneResult (:518).
    two = Diff3D.parse_ldraw("3 16 0 0 0 1 0 0 0 1 0\n")
    @test length(two.scene.children[1].geometry.positions) == 18
    sub = Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 a.dat\n"; library=u -> u == "parts/a.dat" ? "0 !LDRAW_ORG Part\n3 16 0 0 0 1 0 0 0 1 0\n" : nothing)
    @test length(sub.scene.children[1].children[1].geometry.positions) == 9
    # default_materials adds colours 16 and 24 (addDefaultMaterials, :1952-1960)
    d = Diff3D.parse_ldraw("3 16 0 0 0 1 0 0 0 1 0\n"; default_materials=true)
    @test d.codes == ["16", "24"] && isempty(d.warnings)
    @test d.scene.children[1].material === d.materials[1]
    # building steps (computeBuildingSteps, :2472-2495): three.js r186 counts
    # 6 for c04_mpd, the steps of the sub-models included.
    steps = _ldv_parse(_LDV_FIXTURE["cases"]["c04_mpd"])
    @test steps.num_building_steps == 6 && object_user_data(steps.scene)["numBuildingSteps"] == 6
    # load_ldraw reads a file and its library directory.
    dir = mktempdir()
    mkpath(joinpath(dir, "parts"))
    write(joinpath(dir, "parts", "b.dat"), "0 !LDRAW_ORG Part\n3 16 0 0 0 1 0 0 0 1 0\n")
    write(joinpath(dir, "m.ldr"), "1 4 0 0 0 1 0 0 0 1 0 0 0 1 b.dat\n")
    a = Diff3D.load_ldraw(joinpath(dir, "m.ldr"))
    @test object_user_data(a.scene)["fileName"] == joinpath(dir, "m.ldr")
    @test a.scene.children[1].name == "b.dat" && Diff3D.LDrawLoader(joinpath(dir, "m.ldr")).codes == ["16", "24"]
    # a name outside the library directory is not read
    write(joinpath(dir, "secret.dat"), "3 16 0 0 0 1 0 0 0 1 0\n")
    mkpath(joinpath(dir, "lib"))
    @test_throws ArgumentError Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 ../secret.dat\n"; library=joinpath(dir, "lib"))
    # ldconfig: preloadMaterials reads its "0 !COLOUR" lines first.
    write(joinpath(dir, "LDConfig.ldr"), "0 !COLOUR Black CODE 0 VALUE #1B2A34 EDGE #808080\n0 !COLOUR Main CODE 16 VALUE #00FF00 EDGE #333333\n")
    c = Diff3D.parse_ldraw("3 16 0 0 0 1 0 0 0 1 0\n"; ldconfig=joinpath(dir, "LDConfig.ldr"), default_materials=true)
    @test c.codes == ["0", "16", "24"] && c.scene.children[1].material === c.materials[2]
end

# The real files are three.js r186 examples/models/ldraw/officialLibrary/models,
# read from $DIFF3D_THREEJS_MODELS/ldraw when that is set; their expected
# digests come from LDrawLoader.load under Node as above. The digest is the
# SHA-256 of one line per group ("G|name|buildingStep|position bytes") and per
# mesh or line object ("M|vertices|positions|normals|material names"), the
# conditional lines left out.
function _ldv_digest_lines!(out, obj)
    if obj isa Group && haskey(object_user_data(obj), "type")
        ud = object_user_data(obj)
        p = obj.position
        push!(out, "G|$(obj.name)|$(ud["buildingStep"])|$(_ldv_sha16d([p.x, p.y, p.z]))")
        foreach(c -> _ldv_digest_lines!(out, c), obj.children)
        return out
    end
    parts = obj isa Group ? obj.children : [obj]
    pos = reduce(vcat, [p.geometry.positions for p in parts])
    kind = parts[1] isa Mesh ? "M" : "L"
    nrm = kind == "M" ? _ldv_sha16(reduce(vcat, [p.geometry.normals for p in parts])) : ""
    names = join([material_state(p.material).name for p in parts], ",")
    push!(out, "$kind|$(length(pos) ÷ 3)|$(_ldv_sha16(pos))|$nrm|$names")
    return out
end

@testset "LDrawLoader: three.js example models" begin
    dir = get(ENV, "DIFF3D_THREEJS_MODELS", "")
    for (name, want) in sort(collect(_LDV_FIXTURE["real"]); by=first)
        path = joinpath(dir, "ldraw", name)
        if isempty(dir) || !isfile(path) || bytes2hex(sha256(read(path))) != want["sha256"]
            @test_skip name
            continue
        end
        asset = Diff3D.load_ldraw(path; library=nothing)
        lines = _ldv_digest_lines!(String[], asset.scene)
        @test length(lines) == want["lines"]
        @test bytes2hex(sha256(join(lines, "\n"))) == want["digest"]
        @test length(asset.materials) == want["nlib"]
    end
end

# A fixed-seed generator (Knuth's MMIX linear congruential constants), so the
# mutations do not depend on the Random stdlib's stream.
mutable struct _LDVRng
    state::UInt64
end
function _ldv_next!(rng::_LDVRng, n::Int)
    rng.state = rng.state * 0x5851f42d4c957f2d + 0x14057b7ef767814f
    return Int((rng.state >> 33) % UInt64(n)) + 1
end

# Mutate seeds by overwriting, truncating, inserting and deleting bytes,
# checking that `f` returns or raises ArgumentError on each result.
function _ldv_fuzz(f, seeds::Vector{Vector{UInt8}}, n::Int, seed::Int, alphabet::Vector{UInt8})
    rng = _LDVRng(UInt64(seed))
    for _ in 1:n
        b = copy(seeds[_ldv_next!(rng, length(seeds))])
        for _ in 1:_ldv_next!(rng, 4)
            isempty(b) && break
            k = _ldv_next!(rng, length(b))
            op = _ldv_next!(rng, 4)
            if op == 1
                b[k] = UInt8(_ldv_next!(rng, 256) - 1)
            elseif op == 2
                resize!(b, k - 1)
            elseif op == 3
                insert!(b, k, alphabet[_ldv_next!(rng, length(alphabet))])
            else
                deleteat!(b, k)
            end
        end
        _ldv_returns_or_argument_error(() -> f(b)) || return false
    end
    return true
end

function _ldv_allocations(f)
    f()
    return @allocated f()
end

@testset "LDrawLoader: hostile and truncated input raise ArgumentError" begin
    lib(files) = url -> get(files, url, nothing)
    brick = "0 !LDRAW_ORG Part\n3 16 0 0 0 1 0 0 0 1 0\n"
    # three.js never settles a file that includes itself (its fetch waits on
    # its own promise, LDrawLoader.js:666-690); Diff3D raises.
    @test_throws "includes itself" Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 a.dat\n";
        library=lib(Dict("parts/a.dat" => "1 16 0 0 0 1 0 0 0 1 0 0 0 1 b.dat\n",
                         "parts/b.dat" => "0 !LDRAW_ORG Primitive\n1 16 0 0 0 1 0 0 0 1 0 0 0 1 A.DAT\n")))
    @test_throws "includes itself" Diff3D.parse_ldraw("0 FILE m.ldr\n1 16 0 0 0 1 0 0 0 1 0 0 0 1 s.ldr\n0 FILE s.ldr\n1 16 0 0 0 1 0 0 0 1 0 0 0 1 s.ldr\n")
    # nesting depth
    chain = Dict("parts/f$k.dat" => "1 16 0 0 0 1 0 0 0 1 0 0 0 1 f$(k + 1).dat\n" for k in 1:300)
    chain["parts/f301.dat"] = brick
    @test_throws "nested more than" Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 f1.dat\n"; library=lib(chain))
    # Primitives merged into their parents: 8^8 copies of one triangle.
    prims = Dict("parts/p0.dat" => "0 !LDRAW_ORG Primitive\n3 16 0 0 0 1 0 0 0 1 0\n")
    for k in 1:8
        prims["parts/p$k.dat"] = "0 !LDRAW_ORG Primitive\n" * "1 16 0 0 0 1 0 0 0 1 0 0 0 1 p$(k - 1).dat\n"^8
    end
    @test_throws "faces and lines while merging" Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 p8.dat\n"; library=lib(prims))
    @test @allocated(try Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 p8.dat\n"; library=lib(prims)) catch end) < 4 << 30
    # Sub-models instanced in sub-models: 8^8 groups.
    models = Dict("models/m0.ldr" => brick)
    for k in 1:8
        models["models/m$k.ldr"] = "1 16 0 0 0 1 0 0 0 1 0 0 0 1 m$(k - 1).ldr\n"^8
    end
    @test_throws "groups and objects" Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 m8.ldr\n"; library=lib(models))
    # numbers three.js would turn into NaN or Infinity
    for bad in ("3 16 0 0 0 1 0 0 0 1\n", "3 16 0 0 0 1 0 0 0 1 x\n", "3 16 0 0 0 1e400 0 0 0 1 0\n",
                "2 24 0 0 0 NaN 0 0\n", "5 24 0 0 0 1 0 0 0 1 0 1 1\n",
                "1 16 0 0 0 1e300 0 0 0 1e300 0 0 0 1e300 s.dat\n",
                # Object.prototype keys as colour codes and file names
                "3 constructor 0 0 0 1 0 0 0 1 0\n", "1 16 0 0 0 1 0 0 0 1 0 0 0 1 __proto__\n",
                "0 !COLOUR X CODE toString VALUE #FF0000 EDGE #000000\n")
        @test_throws ArgumentError Diff3D.parse_ldraw(bad; library=lib(Dict("parts/s.dat" => "0 !LDRAW_ORG Part\n3 16 1e300 0 0 1 0 0 0 1 0\n")))
    end
    # The library must answer with text, bytes or nothing.
    @test_throws ArgumentError Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 s.dat\n"; library=url -> 42)
    @test_throws ArgumentError Diff3D.parse_ldraw("3 16 0 0 0 1 0 0 0 1 0\n"; library=17)
    # Every prefix of a multi-part model, and mutations of all the cases.
    spec = _LDV_FIXTURE["cases"]["c04_mpd"]
    text = Vector{UInt8}(String(spec["main"]))
    @test all(k -> _ldv_returns_or_argument_error(() -> Diff3D.parse_ldraw(text[1:k])), 0:length(text))
    for (n, (name, spec)) in enumerate(sort(collect(_LDV_FIXTURE["cases"]); by=first))
        haskey(spec, "main") || continue
        files = Dict{String,String}(String(k) => String(v) for (k, v) in get(spec, "files", Dict{String,Any}()))
        prefix = String(get(spec, "library", ""))
        seeds = [Vector{UInt8}(String(spec["main"]))]
        @test _ldv_fuzz(b -> Diff3D.parse_ldraw(b; library=url -> get(files, prefix * url, nothing),
                                               conditional_lines=true), seeds, 60, 20261208 + n,
                        UInt8.(collect("0123456789 -.e\n#FILEBCOUR!x")))
    end
end

@testset "LDrawLoader: loading is linear in the model" begin
    # n instances of a part made of one primitive with 12 faces and 12 lines,
    # in n/8 steps; 8 times the instances, 8 times the work.
    part = "0 !LDRAW_ORG Part\n0 BFC CERTIFY CCW\n1 16 0 0 0 1 0 0 0 1 0 0 0 1 box.dat\n"
    box = "0 !LDRAW_ORG Primitive\n0 BFC CERTIFY CCW\n" *
          join(("4 16 0 $k 0 1 $k 0 1 $(k + 1) 0 0 $(k + 1) 0\n2 24 0 $k 0 1 $k 0\n" for k in 0:11))
    files = Dict("parts/part.dat" => part, "p/box.dat" => box)
    model(n) = join(("1 $(k % 3) $(k % 97) $(k ÷ 97) 0 1 0 0 0 1 0 0 0 1 part.dat\n" * (k % 8 == 0 ? "0 STEP\n" : "") for k in 1:n))
    small, large = model(500), model(4000)
    parse(t) = Diff3D.parse_ldraw(t; library=url -> get(files, url, nothing))
    @test length(parse(large).scene.children) == 4000
    @test _ldv_allocations(() -> parse(large)) < 10 * _ldv_allocations(() -> parse(small))
    # One part of n quads on a grid: normal smoothing and the buffers.
    flat(n) = "0 !LDRAW_ORG Part\n" * join(("4 16 $(k % 300) $(k ÷ 300) 0 $(k % 300 + 1) $(k ÷ 300) 0 " *
                                            "$(k % 300 + 1) $(k ÷ 300 + 1) 0 $(k % 300) $(k ÷ 300 + 1) 0\n" for k in 0:n-1))
    small, large = flat(2000), flat(16000)
    @test _ldv_allocations(() -> Diff3D.parse_ldraw(large)) < 10 * _ldv_allocations(() -> Diff3D.parse_ldraw(small))
end
