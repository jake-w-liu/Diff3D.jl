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
    # in n/8 steps; 8 times the instances, 8 times the work. The bounds allow
    # twice linear growth (buffers grow by doubling, so 8 times the input
    # measured 9.2 times the bytes); quadratic work would take 64 times.
    part = "0 !LDRAW_ORG Part\n0 BFC CERTIFY CCW\n1 16 0 0 0 1 0 0 0 1 0 0 0 1 box.dat\n"
    box = "0 !LDRAW_ORG Primitive\n0 BFC CERTIFY CCW\n" *
          join(("4 16 0 $k 0 1 $k 0 1 $(k + 1) 0 0 $(k + 1) 0\n2 24 0 $k 0 1 $k 0\n" for k in 0:11))
    files = Dict("parts/part.dat" => part, "p/box.dat" => box)
    model(n) = join(("1 $(k % 3) $(k % 97) $(k ÷ 97) 0 1 0 0 0 1 0 0 0 1 part.dat\n" * (k % 8 == 0 ? "0 STEP\n" : "") for k in 1:n))
    small, large = model(500), model(4000)
    parse(t) = Diff3D.parse_ldraw(t; library=url -> get(files, url, nothing))
    @test length(parse(large).scene.children) == 4000
    @test _ldv_allocations(() -> parse(large)) < 16 * _ldv_allocations(() -> parse(small))
    # One part of n quads on a grid: normal smoothing and the buffers.
    flat(n) = "0 !LDRAW_ORG Part\n" * join(("4 16 $(k % 300) $(k ÷ 300) 0 $(k % 300 + 1) $(k ÷ 300) 0 " *
                                            "$(k % 300 + 1) $(k ÷ 300 + 1) 0 $(k % 300) $(k ÷ 300 + 1) 0\n" for k in 0:n-1))
    small, large = flat(2000), flat(16000)
    @test _ldv_allocations(() -> Diff3D.parse_ldraw(large)) < 16 * _ldv_allocations(() -> Diff3D.parse_ldraw(small))
end

# VRML oracle: three.js r186 VRMLLoader.parse( text, 'base/' ) under Node 26
# (its vendored chevrotain; TextureLoader.load replaced by a stub returning an
# empty Texture, as no image is read) on the cases in fixtures/vrml_r186.json.
# For each object the fixture keeps its type, name, visibility, renderOrder and
# transform, and for each mesh, line and point object its vertex count, the
# first 16 hex digits of the SHA-256 of its Float32 position, normal, uv and
# colour attributes over the vertices drawn (of the index too for an indexed
# geometry), and its material. "error" cases are those where three.js throws.
#
# Visual check (128 x 128, as for LDraw above; three.js r186 VRMLLoader beside
# parse_vrml of one file with a Background, a Box, a creased IndexedFaceSet
# with vertex colours, a PixelTexture and an IndexedLineSet, one directional
# light): render! 255 (mean 1.2; of the 125 pixels over 32, 119 are on the
# line rectangle, which render! rasterizes differently, and 6 on silhouette
# edges), viewer 1 (mean 0.23).

const _VRV_FIXTURE = Diff3D._json_parse(read(joinpath(@__DIR__, "fixtures", "vrml_r186.json")))

_vrv_num(x) = x isa AbstractString ? (x == "NaN" ? NaN : x == "Infinity" ? Inf : -Inf) : Float64(x)
_vrv_sha16(v) = bytes2hex(sha256(reinterpret(UInt8, Float32.(v .+ 0.0))))[1:16]
_vrv_index_sha16(idx) = bytes2hex(sha256("[" * join(idx, ", ") * "]"))[1:16]

const _VRV_TYPES = Dict("Scene" => Scene, "Group" => Group, "Object3D" => Group, "Mesh" => Mesh,
                        "LineSegments" => LineSegments, "Points" => PointsObject,
                        "PerspectiveCamera" => PerspectiveCamera, "OrthographicCamera" => OrthographicCamera)
const _VRV_SIDES = Dict(0 => :front, 1 => :back, 2 => :double)
const _VRV_WRAPS = Dict(1000 => :repeat, 1001 => :clamp)

# Matrix4.compose( position, quaternion, scale ) of three.js's object.
function _vrv_matrix(p, q, s)
    g = Group()
    g.position = Vec3(_vrv_num.(p)...)
    g.rotation = euler_from_quaternion(Quaternion(_vrv_num.(q)...))
    g.scale = Vec3(_vrv_num.(s)...)
    return compute_local_matrix(g)
end

function _vrv_material_ok(path, m, w)
    kinds = Dict("MeshPhongMaterial" => MeshPhongMaterial, "MeshBasicMaterial" => MeshBasicMaterial,
                 "PointsMaterial" => PointsMaterial, "LineBasicMaterial" => LineBasicMaterial)
    ok = m isa kinds[w["type"]] && material_state(m).name == w["name"]
    close(c, v) = maximum(abs.([c.r, c.g, c.b] .- Float64.(v))) < 1e-12
    ok &= close(m.color, w["color"]) && abs(m.opacity - w["opacity"]) < 1e-15
    # LineBasicMaterial and PointsMaterial are transparent below opacity 1.
    ok &= (m isa Union{LineBasicMaterial,PointsMaterial} ? m.opacity < 1 : m.transparent) == w["transparent"]
    ok &= m.depth_write == w["depthWrite"] && m.depth_test == w["depthTest"] && material_state(m).fog == w["fog"]
    hasproperty(m, :side) && (ok &= m.side == _VRV_SIDES[Int(w["side"])] && m.vertex_colors == w["vertexColors"])
    haskey(w, "emissive") && (ok &= close(m.emissive, w["emissive"]))
    haskey(w, "specular") && (ok &= close(m.specular, w["specular"]) && m.shininess == w["shininess"])
    t = get(w, "map", nothing)
    if t === nothing
        ok &= !hasproperty(m, :map) || m.map === nothing
    else
        x = m.map
        ok &= x.wrap_s == _VRV_WRAPS[Int(t["wrapS"])] && x.wrap_t == _VRV_WRAPS[Int(t["wrapT"])] &&
              x.colorspace == :srgb && [x.offset.x, x.offset.y] == t["offset"] &&
              [x.repeat.x, x.repeat.y] == t["repeat"] && [x.center.x, x.center.y] == t["center"] &&
              x.rotation == t["rotation"]
        if t["type"] == "data"
            # DataTexture rows start at v = 0; Diff3D's first row is the top.
            W, H = Int(t["width"]), Int(t["height"])
            ok &= size(x.data) == (H, W, 4) && x.filter == :nearest &&
                  [round(Int, 255 * x.data[H - y, c + 1, k]) for y in 0:H-1 for c in 0:W-1 for k in 1:4] == t["data"]
        end
    end
    ok || println("$path: material differs from three.js")
    return ok
end

function _vrv_check(path, w, o)
    o isa _VRV_TYPES[w["type"]] || return (println("$path: $(typeof(o)), three.js $(w["type"])"); false)
    # The Background ground (SphereGeometry thetaStart π/2, VRMLLoader.js:974)
    # has render order 1, standing for three.js's material.id order.
    p = o isa Mesh ? geometry_parameters(o.geometry) : nothing
    ground = p !== nothing && hasproperty(p, :theta_start) && p.theta_start == 0.5π && !o.material.depth_test
    ok = o.name == w["name"] && o.visible == w["visible"] &&
         o.render_order == (ground ? 1.0 : _vrv_num(w["renderOrder"]))
    d = maximum(abs.(collect(compute_local_matrix(o).e) .- collect(_vrv_matrix(w["p"], w["q"], w["s"]).e)))
    ok &= d < 1e-12
    if haskey(w, "g")
        g, gw = o.geometry, w["g"]
        n = Int(gw["count"])
        if haskey(gw, "index") && hasproperty(geometry_parameters(g), :radial_segments)
            # Cone and Cylinder: see "Cone and Cylinder use three.js's parameters".
        elseif haskey(gw, "index")
            # Box and Sphere: Diff3D's generators build three.js's vertices and index.
            ok &= g.n_vertices == n
            ok &= _vrv_index_sha16(g.indices .- 1) == gw["index"] && _vrv_sha16(g.positions) == gw["position"] &&
                  _vrv_sha16(g.normals) == gw["normal"] && _vrv_sha16(g.uvs) == gw["uv"]
        else
            ok &= g.n_vertices == n && _vrv_sha16(g.positions[1:3n]) == gw["position"]
            haskey(gw, "normal") ? (ok &= _vrv_sha16(g.normals) == gw["normal"]) : (ok &= isempty(g.normals))
            # A mapped mesh without texture coordinates reads uv (0, 0), WebGL's
            # value for the missing attribute.
            haskey(gw, "uv") ? (ok &= _vrv_sha16(g.uvs) == gw["uv"]) :
                (ok &= isempty(g.uvs) || (o.material.map !== nothing && all(iszero, g.uvs)))
        end
        c = get(g.attributes, :color, nothing)
        haskey(gw, "color") ? (ok &= c !== nothing && _vrv_sha16(c.data[1:3n]) == gw["color"]) : (ok &= c === nothing)
        ok &= _vrv_material_ok(path, o.material, w["m"])
    end
    if haskey(w, "camera")
        c = w["camera"]
        ok &= o isa PerspectiveCamera ? abs(rad2deg(o.fov) - c["fov"]) < 1e-12 :
              (o.left, o.right, o.top, o.bottom) == (c["left"], c["right"], c["top"], c["bottom"])
        haskey(c["userData"], "focalDistance") &&
            (ok &= object_user_data(o)["focalDistance"] == c["userData"]["focalDistance"])
    end
    length(o.children) == length(w["c"]) || return (println("$path: $(length(o.children)) children, three.js $(length(w["c"]))"); false)
    for (k, (x, y)) in enumerate(zip(w["c"], o.children))
        ok &= _vrv_check("$path/$k", x, y)
    end
    ok || println("$path: differs from three.js")
    return ok
end

@testset "VRMLLoader: hand-written files match three.js r186" begin
    for (name, text) in sort(collect(_VRV_FIXTURE["cases"]); by=first)
        want = _VRV_FIXTURE["oracle"][name]
        if haskey(want, "error") || name == "e11_degenerate_index"
            # three.js throws: no "#VRML V2.0" (VRMLLoader.js:3335), lexing and
            # parsing errors (:3378, :138; ColorInterpolator lexes as an
            # Identifier through the NodeName alternation, :183-198; a ROUTE
            # field named after a node type, Box1.translation, lexes as Box1 then
            # "."), USE without DEF (:2833), a single ground colour (:3301), an
            # IndexedLineSet with colours and no colorIndex (:2004), a USE inside
            # the node it names (stack overflow), a decimal RGB pixel
            # (hex.substring, :1340). e11 repeats a -1, so three.js reads
            # coordinates at index -1 and draws NaN vertices; Diff3D raises.
            @test_throws ArgumentError Diff3D.parse_vrml(String(text))
            continue
        end
        asset = Diff3D.parse_vrml(String(text))
        @test _vrv_check(name, want["tree"], asset.scene) || (println("case $name"); false)
        @test asset.warnings == want["warn"]
        @test isequal(asset.world_info, want["worldInfo"])
        @test isequal(get(object_user_data(asset.scene), "worldInfo", nothing), want["worldInfo"])
    end
end

@testset "VRMLLoader: Cone and Cylinder use three.js's parameters" begin
    # buildConeNode / buildCylinderNode (VRMLLoader.js:2190, 2238):
    # ConeGeometry( radius, height, 16, 1, openEnded ) and
    # CylinderGeometry( radius, radius, height, 16, 1 ). Diff3D's generators
    # share one centre vertex per cap where three.js's have one per segment
    # (docs/src/compatibility.md), so the vertex lists are not compared.
    asset = Diff3D.parse_vrml(String(_VRV_FIXTURE["cases"]["v07_cone_cyl"]))
    open_cone, cone, cyl = (c.geometry for c in asset.scene.children)
    @test geometry_parameters(open_cone) == (radius=0.5, height=1.5, radial_segments=16, height_segments=1,
                                             open_ended=true, theta_start=0.0, theta_length=2π)
    @test geometry_parameters(cone).radius == 1.0 && !geometry_parameters(cone).open_ended
    @test geometry_parameters(cyl).radius_top == geometry_parameters(cyl).radius_bottom == 0.3 &&
          geometry_parameters(cyl).height == 2.5 && geometry_parameters(cyl).radial_segments == 16
end

@testset "VRMLLoader: textures and Background" begin
    dir = mktempdir()
    save_png(joinpath(dir, "t.png"), fill(0.5, 2, 2, 3))
    text = """#VRML V2.0 utf8
    Shape { appearance Appearance { texture ImageTexture { url "t.png" repeatS FALSE } }
            geometry IndexedFaceSet { coord Coordinate { point [ 0 0 0, 1 0 0, 0 1 0 ] } coordIndex [ 0 1 2 ] } }
    """
    write(joinpath(dir, "a.wrl"), text)
    # TextureLoader reads path + url (VRMLLoader.js:1478, 3332), sRGB, linear
    # filtering with mipmaps; a mesh without texCoord samples uv (0, 0).
    mesh = Diff3D.load_vrml(joinpath(dir, "a.wrl")).scene.children[1]
    @test mesh.material.map.wrap_s == :clamp && mesh.material.map.colorspace == :srgb
    @test mesh.geometry.uvs == zeros(6)
    @test Diff3D.VRMLLoader(joinpath(dir, "a.wrl")).scene.children[1].material.map.data == mesh.material.map.data
    # A missing image raises, or is left out and recorded under :skip.
    rm(joinpath(dir, "t.png"))
    @test_throws "was not found" Diff3D.load_vrml(joinpath(dir, "a.wrl"))
    report = MissingTexture[]
    a = Diff3D.load_vrml(joinpath(dir, "a.wrl"); missing_textures=:skip, missing_texture_report=report)
    @test a.scene.children[1].material.map === nothing && length(report) == 1 == length(a.missing_textures)
    @test report[1].reference == "t.png"
    # A TextureTransform without rotation gives three.js a Vector2 rotation
    # (VRMLLoader.js:1517, 1252), a NaN uv transform.
    @test_throws "rotation" Diff3D.parse_vrml("""#VRML V2.0 utf8
        Shape { appearance Appearance { texture PixelTexture { image 1 1 1 0xFF } textureTransform TextureTransform { } }
                geometry Box { } }""")
    # Background: the group is drawn first (renderOrder -Infinity, :992) and
    # the spheres ignore depth (:924, :956).
    bg = Diff3D.parse_vrml(String(_VRV_FIXTURE["cases"]["v10_background"])).scene.children[1]
    @test bg.render_order == -Inf && [m.render_order for m in bg.children] == [0.0, 1.0] && all(m -> !m.material.depth_test && !m.material.depth_write &&
                                                m.material.side == :back, bg.children)
end

# One line per object in tree order: type, name, local matrix and, for a
# drawn object, its geometry and material colour, in units of 1e-5.
_vrv_fmt(x) = string(round(Int, x * 1e5))

function _vrv_digest_lines!(out, o)
    kind = o isa Scene ? "Scene" : o isa Mesh ? "Mesh" : o isa LineSegments ? "LineSegments" :
           o isa PointsObject ? "Points" : o isa PerspectiveCamera ? "PerspectiveCamera" :
           o isa OrthographicCamera ? "OrthographicCamera" : "Group"
    line = "$kind|$(o.name)|" * join(_vrv_fmt.(collect(compute_local_matrix(o).e)), ",")
    if o isa Union{Mesh,LineSegments,PointsObject}
        g = o.geometry
        if g.indices != 1:length(g.indices)
            line *= "|I|" * (haskey(g.attributes, :color) ? "C" : "")
        else
            n = g.n_vertices
            uv = isempty(g.uvs) || (hasproperty(o.material, :map) && all(iszero, g.uvs)) ? "" : _vrv_sha16(g.uvs)
            c = get(g.attributes, :color, nothing)
            line *= "|$n|$(_vrv_sha16(g.positions[1:3n]))|$(isempty(g.normals) ? "" : _vrv_sha16(g.normals))|$uv|" *
                    (c === nothing ? "" : _vrv_sha16(c.data[1:3n]))
        end
        m = o.material
        kind = m isa MeshPhongMaterial ? "MeshPhongMaterial" : m isa MeshBasicMaterial ? "MeshBasicMaterial" :
               m isa PointsMaterial ? "PointsMaterial" : "LineBasicMaterial"
        line *= "|$kind|" * join(_vrv_fmt.((m.color.r, m.color.g, m.color.b)), ",")
    end
    push!(out, line)
    foreach(c -> _vrv_digest_lines!(out, c), o.children)
    return out
end

@testset "VRMLLoader: three.js example models" begin
    # three.js r186 examples/models/vrml; three.js loads each without warnings.
    dir = get(ENV, "DIFF3D_THREEJS_MODELS", "")
    for (name, want) in sort(collect(_VRV_FIXTURE["real"]); by=first)
        path = joinpath(dir, "vrml", name)
        if isempty(dir) || !isfile(path) || bytes2hex(sha256(read(path))) != want["sha256"]
            @test_skip name
            continue
        end
        # The geometry oracle omits map.gif. A complete three.js checkout
        # includes it, and :skip only applies to missing files.
        asset = if name == "meshWithTexture.wrl"
            if isfile(joinpath(dirname(path), "map.gif"))
                @test_throws "not a PNG or JPEG" Diff3D.load_vrml(path; missing_textures=:skip)
            end
            mktempdir() do empty_dir
                result = Diff3D.parse_vrml(read(path); base_path=empty_dir * "/", missing_textures=:skip)
                @test only(result.missing_textures).reference == "map.gif"
                result
            end
        else
            Diff3D.load_vrml(path; missing_textures=:skip)
        end
        lines = _vrv_digest_lines!(String[], asset.scene)
        @test length(lines) == want["lines"]
        @test bytes2hex(sha256(join(lines, "\n"))) == want["digest"]
        @test isempty(asset.warnings)
    end
end

@testset "VRMLLoader: hostile and truncated input raise ArgumentError" begin
    head = "#VRML V2.0 utf8\n"
    @test_throws ArgumentError Diff3D.parse_vrml("")
    @test_throws ArgumentError Diff3D.parse_vrml(UInt8[0xff, 0xfe, 0x00])
    @test_throws ArgumentError Diff3D.parse_vrml(head)
    @test_throws ArgumentError Diff3D.parse_vrml(head * "Shape { geometry Box { size 1 1 } } \0")
    # Nesting, objects and pixels are bounded.
    deep = head * "Group { children " ^ 300 * "Shape { }" * " }" ^ 300
    @test_throws "nested" Diff3D.parse_vrml(deep)
    @test Diff3D.parse_vrml(head * "Group { children " ^ 100 * "Shape { }" * " }" ^ 100) isa Diff3D.VRMLAsset
    # Each level USEs the one before ten times: 10^7 objects from 1 kB.
    bomb = IOBuffer()
    print(bomb, head, "DEF L0 Transform { children Shape { geometry Box { } } }\n")
    for k in 1:7
        print(bomb, "DEF L$k Group { children [ ", repeat("USE L$(k - 1) ", 10), "] }\n")
    end
    @test_throws "objects" Diff3D.parse_vrml(String(take!(bomb)))
    # USE may name a node further on (buildNodeMap runs first,
    # VRMLLoader.js:574-628), so building recurses along the chain.
    chain = head * join(("DEF L$i Group { children USE L$(i + 1) }\n" for i in 1:100_000)) * "DEF L100001 Group { }"
    @test_throws "nested" Diff3D.parse_vrml(chain)
    @test_throws "pixels" Diff3D.parse_vrml(head * "Shape { appearance Appearance { texture PixelTexture { image 65536 65536 1 0xFF } } geometry Box { } }")
    @test_throws "values" Diff3D.parse_vrml(head * "Shape { geometry ElevationGrid { xDimension 100000 zDimension 100000 height [ 0 ] } }")
    # A node that USEs itself (three.js overflows its stack) and indices out of range.
    @test_throws ArgumentError Diff3D.parse_vrml(head * "DEF A Group { children [ USE A ] }")
    @test_throws ArgumentError Diff3D.parse_vrml(head * "Shape { geometry IndexedFaceSet { coord Coordinate { point [ 0 0 0 ] } coordIndex [ 0 5 9 ] } }")
    # Every prefix of every accepted case, and random byte edits of them,
    # either loads or raises ArgumentError.
    seeds = [Vector{UInt8}(codeunits(String(_VRV_FIXTURE["cases"][n]))) for n in sort(collect(keys(_VRV_FIXTURE["cases"])))]
    ok = true
    for s in seeds, k in 0:max(1, length(s) ÷ 97):length(s)
        ok &= _ldv_returns_or_argument_error(() -> Diff3D.parse_vrml(s[1:k]))
    end
    @test ok
    @test _ldv_fuzz(Diff3D.parse_vrml, seeds, 3000, 11, Vector{UInt8}(codeunits("{}[]-0.e1#\"DEFUSE ,\n")))
end

@testset "VRMLLoader: loading is linear in the model" begin
    head = "#VRML V2.0 utf8\n"
    shapes(n) = head * "DEF S Shape { geometry Box { } }\n" * repeat("Transform { translation 1 2 3 children USE S }\n", n)
    function grid(n)
        pts = join(("$x 0 $z" for z in 0:n for x in 0:n), ", ")
        idx = join(("$(z * (n + 1) + x) $(z * (n + 1) + x + 1) $((z + 1) * (n + 1) + x + 1) $((z + 1) * (n + 1) + x) -1"
                    for z in 0:n-1 for x in 0:n-1), " ")
        return head * "Shape { geometry IndexedFaceSet { coord Coordinate { point [ $pts ] } coordIndex [ $idx ] creaseAngle 0.5 } }"
    end
    a, b = shapes(500), shapes(4000)
    @test _ldv_allocations(() -> Diff3D.parse_vrml(b)) < 10 * _ldv_allocations(() -> Diff3D.parse_vrml(a))
    a, b = grid(40), grid(113)   # 1600 and 12769 quads
    @test _ldv_allocations(() -> Diff3D.parse_vrml(b)) < 10 * _ldv_allocations(() -> Diff3D.parse_vrml(a))
end

@testset "LDrawLoader: a hard edge ending at -0 (smoothNormals)" begin
    # smoothNormals (LDrawLoader.js:228-238) keeps a face edge hard when
    # `d0 >= distances[ i ] && d1 <= distances[ i + 1 ]`; -0 >= 0 holds in
    # JavaScript. The edge line runs from (0, 1, 0) to (0, 0, 0), so the ray
    # LDrawLoader keeps has direction (0, 1, 0) and the interval [0, 1]; the
    # shared edge of the two quads starts at (-0, -0, -0), where d0 is -0.
    # Two face colours in a primitive turn on the sub-segment check.
    # Oracle: LDrawLoader r186 under Node: the colour-16 quad keeps its face
    # normal (0, 0, -1) at all six vertices, the colour-4 quad
    # (0.4472135901451111, 0, -0.8944271802902222).
    main = "0 BFC CERTIFY CCW\n2 24 0 1 0 0 0 0\n4 16 -0 -0 -0 0 0.5 0 1 0.5 0 1 -0 -0\n" *
           "4 4 -0 -0 -0 -1 -0 -0.5 -1 0.5 -0.5 0 0.5 0\n1 16 5 0 0 1 0 0 0 1 0 0 0 1 two.dat\n"
    two = "0 !LDRAW_ORG Primitive\n3 16 0 0 0 1 0 0 0 1 0\n3 4 0 0 1 1 0 1 0 1 1\n"
    asset = Diff3D.parse_ldraw(main; library=u -> u == "p/two.dat" ? two : nothing)
    holder = asset.scene.children[1]
    m16, m4 = holder.children
    @test m16.geometry.normals[1:18] == repeat([0.0, 0.0, -1.0], 6)
    @test m4.geometry.normals[1:18] ≈ repeat([0.4472135901451111, 0.0, -0.8944271802902222], 6) atol = 1e-15
end

@testset "LDrawLoader: malformed UTF-8 and file_map types" begin
    # FileLoader decodes with TextDecoder, which replaces malformed UTF-8, so
    # a String holding it reads as its replacement-character decoding does.
    text = "0 !COLOUR R\xa9 CODE 5 VALUE #FF0000 EDGE #000000\n0 !KEYWORDS \xa9\n" *
           "1 5 0 0 0 1 0 0 0 1 0 0 0 1 a\xa9.dat\n3 5 0 0 0 1 0 0 0 1 0\n"
    lib = u -> u == "parts/a�.dat" ? "0 !LDRAW_ORG Part\n0 Author: \xff\n3 16 0 0 0 1 0 0 0 1 0\n" : nothing
    a = Diff3D.parse_ldraw(text; library=lib)
    b = Diff3D.parse_ldraw(Vector{UInt8}(codeunits(text)); library=lib)
    @test material_state(a.materials[1]).name == "R�" == material_state(b.materials[1]).name
    @test a.scene.children[1].name == "a�.dat" && object_user_data(a.scene.children[1])["author"] == "�"
    @test object_user_data(a.scene)["keywords"] == ["�"]
    for bad in (Dict("a.dat" => 1), "abc", nothing, ["a.dat" => "b.dat"])
        @test_throws ArgumentError Diff3D.parse_ldraw("3 16 0 0 0 1 0 0 0 1 0\n"; file_map=bad)
    end
end

@testset "VRML lexer allocates once per token" begin
    # Each token is one String; matching a token must not allocate (a closure
    # in the string matcher boxed a captured index on every call).
    n = 20_000
    text = "#VRML V2.0 utf8\nShape { geometry PointSet { coord Coordinate { point [ " *
           join(("$k.5 -$k 1e-3" for k in 1:n), ", ") * " ] } } }"
    Diff3D._vr_lex(text)
    @test @allocations(Diff3D._vr_lex(text)) < 3n + 100
    @test length(Diff3D._vr_lex(text)) == 3n + 15
end

@testset "LDrawLoader: FILE sections nested in FILE sections" begin
    # The .mpd splitter (LDrawLoader.js:704) looks for lines starting
    # "0 FILE "; "0  FILE a" is still a FILE meta command for the LineParser
    # (:808), so it opens a section that setData parses recursively. three.js
    # r186 under Node loads 3 nested sections and fails 20000 with "Maximum
    # call stack size exceeded"; Diff3D raises instead of overflowing.
    nested(n) = "0 x\n" * repeat("3 16 0 0 0 1 0 0 0 1 0\n0  FILE a\n", n)
    a = Diff3D.parse_ldraw(nested(3))
    @test length(a.scene.children) == 1 && length(a.scene.children[1].geometry.positions) == 18
    @test_throws "FILE sections are nested" Diff3D.parse_ldraw(nested(20_000))
    @test_throws "FILE sections are nested" Diff3D.parse_ldraw("1 16 0 0 0 1 0 0 0 1 0 0 0 1 m.ldr\n";
                                                               library=u -> u == "models/m.ldr" ? nested(500) : nothing)
end
