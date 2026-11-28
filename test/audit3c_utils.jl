using Test, Diff3D, ForwardDiff

# Differential tests of the three.js r186 utility addons ported in
# src/utils_extra.jl. Every oracle number below was produced by running the
# named three.js file under Node v26 on the same inputs.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

# Mulberry32 as three.js MathUtils.seededRandom (MathUtils.js:242-255), as a
# closure with its own int32 state; the Node oracles drive three.js with the
# same generator.
function mulberry32(seed)
    state = Ref(seed % UInt32)
    return function ()
        state[] += 0x6d2b79f5
        t = state[]
        t = (t ⊻ (t >> 15)) * (t | 0x00000001)
        t ⊻= t + (t ⊻ (t >> 7)) * (t | 0x0000003d)
        return Float64(t ⊻ (t >> 14)) / 4294967296.0
    end
end

# 64-bit LCG used to generate morph-target deltas for the Node oracles
# (Knuth's MMIX constants, top 53 bits).
function lcg_unit(seed)
    state = Ref(UInt64(seed))
    return () -> (state[] = state[] * 6364136223846793005 + 1442695040888963407;
                  Float64(state[] >> 11) / 2.0^53)
end

allocation_checks_enabled() =Base.JLOptions().opt_level > 0 && Base.JLOptions().code_coverage == 0

lut_colors(l) = [(c.r, c.g, c.b) for c in l.lut]
# ImageData byte order: RGBA per row, top row first.
lut_image_hex(img) = bytes2hex(vec(permutedims(img[:, 1, :], (2, 1))))

# Lut.updateCanvas on a 1×n `alpha: false` canvas (opaque black before the
# loop writes), serialised as the hex of ImageData.data (Lut.js:257-304).
const LUT_CANVAS = Dict(
    "rainbow32" => "ff2800ffff5000ffff7800ffff9f00ffffc700ffffef00ffefff00ffd4ff00ffbaff00ff9fff00ff85ff00ff6aff00ff50ff00ff35ff00ff1bff00ff00ff00ff00ff1bff00ff35ff00ff50ff00ff6aff00ff85ff00ff9fff00ffbaff00ffd5ff00ffefff00efffff00c7ffff009fffff0078ffff0050ffff0028ffff0000ffff",
    "rainbow7" => "ffb600ffb6ff00ff3dff00ff00ff3dff00ffb6ff00b6ffff0000ffff",
    "rainbow10" => "ff8000ffffff00ffaaff00ff55ff00ff00ff00ff00ff55ff00ffaaff00ffffff0080ffff0000ffff",
    "rainbow3" => "8eff00ff00ff8eff0000ffff",
    "cooltowarm32" => "be1d35ffc93644ffd34f53ffdd6761ffe88070fff2997ffff4a78afff2ad94ffefb29dffecb8a6ffeabeafffe7c4b8ffe4cac1ffe1d0caffdfd6d3ffdcdcdcffd5d9e0ffced5e3ffc8d2e7ffc1cfebffbacbeeffb3c8f2ffadc5f6ffa6c1f9ff9fbefdff95b5fbff86a4f2ff7793e8ff6982dfff5a70d5ff4b5fccff3c4ec2ff",
    "cooltowarm7" => "e3766affefb39effe2cec7ffcdd4e4ffaec5f5ff809deeff3c4ec2ff",
    "cooltowarm10" => "d55356fff6a385ffedb6a2ffe5c9bfffdcdcdcffc6d1e8ffb1c7f3ff9bbcffff6c85e1ff3c4ec2ff",
    "cooltowarm3" => "eabcacffb8caefff3c4ec2ff",
    "blackbody32" => "ffffd7ffffffafffffff87ffffff60ffffff38ffffff10fffdf200fffbdd00fff8c700fff6b200fff39d00fff08700ffee7200ffeb5d00ffe94700ffe63200ffdb2d00ffcf2800ffc42200ffb81d00ffad1800ffa11300ff960e00ff8a0800ff7f0300ff710000ff5e0000ff4b0000ff380000ff260000ff130000ff000000ff",
    "blackbody7" => "ffff49fff8c400ffec6300ffcc2600ff970e00ff560000ff000000ff",
    "blackbody10" => "ffff80ffffff00fff7bb00ffee7600ffe63200ffc12100ff9d1100ff780000ff3c0000ff000000ff",
    "blackbody3" => "f4a400ffa91600ff000000ff",
    "grayscale32" => "f5f5f5ffebebebffe1e1e1ffd7d7d7ffcdcdcdffc3c3c3ffbbbbbbffb4b4b4ffaeaeaeffa7a7a7ffa0a0a1ff9a9a9aff939394ff8c8c8dff868687ff7f7f80ff787879ff727273ff6b6b6cff656565ff5e5e5fff585858ff515151ff4a4a4bff444444ff3c3c3cff323232ff282828ff1e1e1eff141414ff0a0a0aff000000ff",
    "grayscale7" => "d1d1d1ffadadadff8e8e8fff707071ff525252ff2e2e2eff000000ff",
    "grayscale10" => "dfdfdfffbfbfbfffaaaaaaff949495ff7f7f80ff6a6a6bff555555ff404040ff202020ff000000ff",
    "grayscale3" => "a3a3a3ff5c5c5cff000000ff",
)

# ---------------------------------------------------------------------------
# math/Lut.js
# ---------------------------------------------------------------------------

@testset "Lut color tables match three.js" begin
    # Lut.js:26 defaults: rainbow, 32 colors, range [0, 1], n + 1 entries.
    l = Diff3D.Lut()
    @test l.n == 32 && length(l.lut) == 33 && l.min_v == 0.0 && l.max_v == 1.0
    # Lut.js:133-180 with ('rainbow', 7): interior entries interpolate raw bytes.
    @test lut_colors(Diff3D.Lut("rainbow", 7)) == [
        (0.0, 0.0, 1.0), (0.0, 0.7142857142857142, 1.0), (0.0, 1.0, 0.7142857142857144),
        (0.0, 1.0, 0.23809523809523814), (0.23809523809523794, 1.0, 0.0),
        (0.7142857142857139, 1.0, 0.0), (1.0, 0.7142857142857146, 0.0), (1.0, 0.0, 0.0)]
    # ('cooltowarm', 3): the end stops are decoded from sRGB (Lut.js:146, 176).
    @test lut_colors(Diff3D.Lut("cooltowarm", 3)) == [
        (0.04518620437910499, 0.07618538147321911, 0.5394794890033748),
        (0.7211328976034859, 0.7930283224400871, 0.9389978213507626),
        (0.9193899782135077, 0.738562091503268, 0.673202614379085),
        (0.45641102317066595, 0.001214107934117647, 0.019382360952473074)]
    @test lut_colors(Diff3D.Lut("blackbody", 10)) == [
        (0.0, 0.0, 0.0), (0.23529411764705882, 0.0, 0.0), (0.47058823529411764, 0.0, 0.0),
        (0.6143790849673203, 0.06535947712418304, 0.0),
        (0.7581699346405228, 0.13071895424836602, 0.0),
        (0.9019607843137255, 0.19607843137254902, 0.0),
        (0.934640522875817, 0.4640522875816996, 0.0),
        (0.9673202614379085, 0.7320261437908497, 0.0), (1.0, 1.0, 0.0), (1.0, 1.0, 0.5),
        (1.0, 1.0, 1.0)]
    # Entries 1, 2, 17, 32, 33 of the 32-color tables.
    picks(name) = lut_colors(Diff3D.Lut(name, 32))[[1, 2, 17, 32, 33]]
    @test picks("rainbow") == [(0.0, 0.0, 1.0), (0.0, 0.15625, 1.0), (0.0, 1.0, 0.0),
                               (1.0, 0.15625, 0.0), (1.0, 0.0, 0.0)]
    @test picks("cooltowarm") == [
        (0.04518620437910499, 0.07618538147321911, 0.5394794890033748),
        (0.2935049019607843, 0.3732843137254902, 0.7981617647058823),
        (0.8627450980392157, 0.8627450980392157, 0.8627450980392157),
        (0.7463235294117647, 0.11311274509803915, 0.20723039215686279),
        (0.45641102317066595, 0.001214107934117647, 0.019382360952473074)]
    @test picks("blackbody") == [(0.0, 0.0, 0.0), (0.07352941176470588, 0.0, 0.0),
                                 (0.9019607843137255, 0.19607843137254902, 0.0),
                                 (1.0, 1.0, 0.84375), (1.0, 1.0, 1.0)]
    @test picks("grayscale") == [
        (0.0, 0.0, 0.0), (0.0392156862745098, 0.0392156862745098, 0.0392156862745098),
        (0.4980392156862745, 0.4980392156862745, 0.5019607843137255),
        (0.9607843137254902, 0.9607843137254902, 0.9607843137254902), (1.0, 1.0, 1.0)]
    # Lut.js:135: an unknown name falls back to rainbow.
    @test lut_colors(Diff3D.Lut("nonexistent", 5)) == [
        (0.0, 0.0, 1.0), (0.0, 1.0, 1.0), (0.0, 1.0, 0.33333333333333326),
        (0.3333333333333336, 1.0, 0.0), (1.0, 1.0, 0.0), (1.0, 0.0, 0.0)]
    @test_throws ArgumentError Diff3D.Lut("rainbow", -1)
    # Lut('rainbow', 0): only the two end stops; every lookup returns the first.
    empty_lut = Diff3D.Lut("rainbow", 0)
    @test lut_colors(empty_lut) == [(0.0, 0.0, 1.0), (1.0, 0.0, 0.0)]
    @test Diff3D.lut_get_color(empty_lut, 0.3) == Color3(0.0, 0.0, 1.0)
end

@testset "Lut lookups, custom maps and legend image match three.js" begin
    l = Diff3D.Lut("cooltowarm", 32)
    @test Diff3D.lut_set_min!(l, -2) === l
    @test Diff3D.lut_set_max!(l, 3) === l
    # Lut.getColor (Lut.js:206-216) at -5, -2, -1.3, 0, 0.078125, 0.5, 1.7, 2.99, 3, 7.
    got = [let c = Diff3D.lut_get_color(l, v); (c.r, c.g, c.b) end
           for v in (-5, -2, -1.3, 0, 0.078125, 0.5, 1.7, 2.99, 3, 7)]
    low = (0.04518620437910499, 0.07618538147321911, 0.5394794890033748)
    mid = (0.7830882352941176, 0.823529411764706, 0.9056372549019608)
    high = (0.45641102317066595, 0.001214107934117647, 0.019382360952473074)
    @test got == [low, low, (0.4681372549019608, 0.5754901960784314, 0.9102941176470588),
                  mid, mid, (0.8627450980392157, 0.8627450980392157, 0.8627450980392157),
                  (0.9477124183006536, 0.6764705882352942, 0.5784313725490197), high, high, high]
    # three.js returns undefined for these (NaN index); Diff3D raises.
    @test_throws ArgumentError Diff3D.lut_get_color(l, NaN)
    degenerate = Diff3D.lut_set_max!(Diff3D.lut_set_min!(Diff3D.Lut("rainbow", 4), 1), 1)
    @test_throws ArgumentError Diff3D.lut_get_color(degenerate, 1)

    for name in ("rainbow", "cooltowarm", "blackbody", "grayscale"), n in (32, 7, 10, 3)
        img = Diff3D.lut_image(Diff3D.Lut(name, n))
        @test size(img) == (n, 1, 4) && eltype(img) == UInt8
        @test lut_image_hex(img) == LUT_CANVAS[name * string(n)]
    end
    @test_throws ArgumentError Diff3D.lut_image(Diff3D.Lut("rainbow", 0))

    # Lut.addColorMap + setColorMap('mine', 16) (Lut.js:226-232).
    @test Diff3D.lut_add_colormap!(l, "audit3c_mine", [(0.0, 0x102030), (0.3, 0xff0000),
                                                       (0.7, 0x00ff80), (1.0, 0xabcdef)]) === l
    Diff3D.lut_set_colormap!(l, "audit3c_mine", 16)
    @test lut_colors(l) == [
        (0.005181516700061659, 0.014443843592229466, 0.02955683443236377),
        (0.2580065359477124, 0.09934640522875816, 0.14901960784313725),
        (0.45326797385620915, 0.07320261437908496, 0.10980392156862745),
        (0.6485294117647059, 0.047058823529411764, 0.07058823529411765),
        (0.8437908496732026, 0.020915032679738557, 0.03137254901960784),
        (0.96875, 0.03125000000000003, 0.015686274509803935),
        (0.8125, 0.18750000000000006, 0.09411764705882356),
        (0.65625, 0.34375000000000006, 0.17254901960784316),
        (0.4999999999999999, 0.5000000000000001, 0.2509803921568628),
        (0.3437499999999999, 0.6562500000000001, 0.3294117647058824),
        (0.1874999999999999, 0.8125000000000001, 0.407843137254902),
        (0.03124999999999989, 0.9687500000000001, 0.4862745098039216),
        (0.11176470588235302, 0.9673202614379085, 0.5745098039215687),
        (0.25147058823529417, 0.9264705882352942, 0.6651960784313726),
        (0.3911764705882353, 0.8856209150326797, 0.7558823529411764),
        (0.5308823529411765, 0.8447712418300654, 0.8465686274509805),
        (0.407240211891531, 0.6104955708001716, 0.8631572134510892)]
    @test lut_image_hex(Diff3D.lut_image(l)) ==
          "87d7d8ff64e2c1ff40ecaaff1df793ff08f77cff30cf68ff58a754ff7f8040ffa7582cffcf3018fff70804ffd70508ffa50c12ff74131cff421926ff102030ff"
    @test_throws ArgumentError Diff3D.lut_add_colormap!(l, "audit3c_empty", Tuple{Float64,Int}[])
    @test_throws ArgumentError Diff3D.lut_add_colormap!(l, "audit3c_nan", [(NaN, 0x000000)])
    # A map starting above 0 makes Lut.updateCanvas read map[-1] and throw.
    Diff3D.lut_add_colormap!(l, "audit3c_late", [(0.5, 0x000000), (1.0, 0xffffff)])
    @test_throws ArgumentError Diff3D.lut_image(Diff3D.Lut("audit3c_late", 4))
    copied = copy(l)
    @test copied.lut == l.lut && copied.lut !== l.lut && copied.min_v == -2.0
end

# ---------------------------------------------------------------------------
# math/SimplexNoise.js
# ---------------------------------------------------------------------------

@testset "SimplexNoise is bit-identical to three.js for the same random sequence" begin
    # new SimplexNoise({ random: mulberry32(1) }) (SimplexNoise.js:34-47).
    noise = Diff3D.SimplexNoise(random=mulberry32(1))
    @test noise.perm[1:16] == [160, 0, 135, 251, 247, 71, 156, 184, 109, 254, 116, 125, 35, 103, 63, 39]
    @test noise.perm[257:512] == noise.perm[1:256]
    @test Diff3D.SimplexNoise(random=mulberry32(20260611)).perm[1:16] ==
          [23, 10, 157, 171, 13, 20, 143, 51, 195, 87, 224, 179, 121, 210, 24, 48]
    # noise / noise3d / noise4d at the first points of mulberry32(100) * 100 - 50.
    for (x, y, v) in ((-29.56401330884546, -18.517878046259284, 0.2255924456123681),
                      (3.191873920150101, 38.85124672669917, 0.3871576943790659),
                      (5.225575249642134, 18.65262044593692, -0.6682482101851953),
                      (-48.60921388026327, 2.088366146199405, -0.627438460073206))
        @test Diff3D.simplex_noise(noise, x, y) === v
    end
    for (x, y, z, v) in ((47.65425103250891, -42.80746169388294, 23.44733707141131, 0.3532206980278116),
                         (-24.711297755129635, 13.011273951269686, -28.57354087755084, 0.437973815706762),
                         (23.29770855139941, -28.682760754600167, 3.5862156422808766, -0.2229741481959585),
                         (32.44094809051603, -1.636635116301477, -8.760702842846513, -0.44445426651603237))
        @test Diff3D.simplex_noise(noise, x, y, z) === v
    end
    for (x, y, z, w, v) in ((-7.6674038311466575, 6.050020758993924, 34.423923096619546, 37.49992800876498, 0.8694127899128739),
                            (-45.86263848468661, 23.39209644123912, -12.893969542346895, 44.3228943971917, 0.792623730667035),
                            (11.518797487951815, -8.380645513534546, 12.864658725447953, -39.79300954379141, -0.10572988572030306),
                            (1.5478925313800573, -25.497470260597765, 43.02126304246485, 47.72598466370255, -0.1627883260899261))
        @test Diff3D.simplex_noise(noise, x, y, z, w) === v
    end
    # Edge points: lattice points, negatives, and cells past 2^31 where
    # three.js's `i & 255` wraps through ToInt32.
    edges = ((0.0, 0.0, 0.0, 0.0), (1.0, 2.0, 3.0, 4.0), (-1.5, -2.25, -3.125, 0.5),
             (3000000077.3, -4000000005.7, 1000000.1, 25000000000.3), (255.9, 256.1, -0.1, 511.5))
    e2 = [0.0, -0.23526496123584156, -0.0064407992329679215, 0.46978127745031867, -0.10082161635342175]
    e3 = [0.0, 0.0, 0.16862000153310014, -0.20980342851721537, 0.7208538126748327]
    e4 = [0.0, 0.13508598596204313, 0.21740648773376897, 0.3400344252546474, -0.301785047131511]
    for (k, p) in enumerate(edges)
        @test Diff3D.simplex_noise(noise, p[1], p[2]) === e2[k]
        @test Diff3D.simplex_noise(noise, p[1], p[2], p[3]) === e3[k]
        @test Diff3D.simplex_noise(noise, p...) === e4[k]
    end
    # Left-to-right sums of all 200 values per dimension for both seeds; any
    # single-bit difference changes them.
    sums = Dict(1 => (-4.347988044721297, 1.3236976592740795, 3.1563244354342697),
                20260611 => (-4.916241870239538, -12.112189192976686, -3.353336467696286))
    for seed in (1, 20260611)
        sn = Diff3D.SimplexNoise(random=mulberry32(seed))
        points = mulberry32(seed + 99)
        coord() = (points() - 0.5) * 100
        acc = [0.0, 0.0, 0.0]
        for _ in 1:200
            acc[1] += Diff3D.simplex_noise(sn, coord(), coord())
        end
        for _ in 1:200
            acc[2] += Diff3D.simplex_noise(sn, coord(), coord(), coord())
        end
        for _ in 1:200
            acc[3] += Diff3D.simplex_noise(sn, coord(), coord(), coord(), coord())
        end
        @test Tuple(acc) === sums[seed]
    end
    # three.js yields NaN for non-finite input; a random() outside [0, 1)
    # would index past the permutation table.
    @test_throws ArgumentError Diff3D.simplex_noise(noise, NaN, 0.0)
    @test_throws ArgumentError Diff3D.simplex_noise(noise, 0.0, Inf, 1.0)
    @test_throws ArgumentError Diff3D.simplex_noise(noise, 0.0, 1.0, 2.0, -Inf)
    @test_throws ArgumentError Diff3D.SimplexNoise(random=() -> 1.0)
    @test_throws ArgumentError Diff3D.SimplexNoise(random=() -> -0.25)
end

# Measured inside fixed-arity functions after a warm-up call, as
# test/camera_pose_allocations.jl does (on 1.10 a testset-scope call boxes the
# result and a varargs helper is not specialized).
simplex_allocations(noise, x, y) =
    (Diff3D.simplex_noise(noise, x, y); @allocated Diff3D.simplex_noise(noise, x, y))
simplex_allocations(noise, x, y, z) =
    (Diff3D.simplex_noise(noise, x, y, z); @allocated Diff3D.simplex_noise(noise, x, y, z))
simplex_allocations(noise, x, y, z, w) =
    (Diff3D.simplex_noise(noise, x, y, z, w); @allocated Diff3D.simplex_noise(noise, x, y, z, w))

@testset "SimplexNoise differentiates in its coordinates" begin
    noise = Diff3D.SimplexNoise(random=mulberry32(1))
    @test (@inferred Diff3D.simplex_noise(noise, 0.3, 0.4)) isa Float64
    @test (@inferred Diff3D.simplex_noise(noise, 0.3, 0.4, 0.5, 0.6)) isa Float64
    for n in 2:4
        f(p) = Diff3D.simplex_noise(noise, p...)
        p = [0.37, -1.21, 2.53, 0.77][1:n]
        g = ForwardDiff.gradient(f, p)
        # Central differences inside the same simplex (step 1e-6).
        h = 1e-6
        fd = [(f(p .+ h .* ((1:n) .== k)) - f(p .- h .* ((1:n) .== k))) / 2h for k in 1:n]
        @test isapprox(g, fd; atol=1e-8)
        @test isapprox(Diff3D.reverse_gradient(f, p), g; rtol=1e-13, atol=1e-15)
        @test ForwardDiff.value(f(ForwardDiff.Dual.(p, 1.0))) === f(p)
    end
    if allocation_checks_enabled()
        @test simplex_allocations(noise, 0.3, 0.4) == 0
        @test simplex_allocations(noise, 0.3, 0.4, 0.5) == 0
        @test simplex_allocations(noise, 0.3, 0.4, 0.5, 0.6) == 0
    end
end

# ---------------------------------------------------------------------------
# math/MeshSurfaceSampler.js
# ---------------------------------------------------------------------------

# Random geometry drawn from mulberry32(seed) in the order the Node oracle
# uses (positions, normals, uvs, RGBA colors, then indices). Indexed: face 3
# repeats a corner (zero area). Unindexed: face 2's third corner repeats its
# first.
function sampler_test_geometry(seed, nv, nf; indexed, attributes)
    r = mulberry32(seed)
    n = indexed ? nv : 3nf
    pos = [(r() - 0.5) * 4 for _ in 1:3n]
    nor = attributes ? [(r() - 0.5) * 2 for _ in 1:3n] : Float64[]
    uv = attributes ? [r() for _ in 1:2n] : Float64[]
    col = attributes ? [r() for _ in 1:4n] : nothing
    if indexed
        idx = [floor(Int, r() * nv) + 1 for _ in 1:3nf]
        idx[7] = idx[8]
        geo = BufferGeometry(pos, nor, uv, idx, nv, nf)
    else
        pos[16:18] = pos[10:12]
        geo = BufferGeometry(pos, nor, uv, Int[], n, 0)
    end
    col === nothing || set_attribute!(geo, :color, col, 4)
    return geo
end

function sampler_test_run(geo, weight, seed, count)
    sampler = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(geo; weight_attribute=weight,
                                                               random=mulberry32(seed)))
    samples = [Diff3D.sampler_sample(sampler) for _ in 1:count]
    flat(q) = (q.position.x, q.position.y, q.position.z, q.normal.x, q.normal.y, q.normal.z,
               q.color.r, q.color.g, q.color.b, q.uv.x, q.uv.y)
    sums = foldl((acc, q) -> acc .+ flat(q), samples; init=ntuple(_ -> 0.0, 11))
    return sampler, flat(samples[1]), sums
end

sampler_sample_count(sampler, n) = (for _ in 1:n; Diff3D.sampler_sample(sampler); end)

@testset "MeshSurfaceSampler draws the samples three.js draws" begin
    # new MeshSurfaceSampler( mesh ).setWeightAttribute( 'color' ).build(),
    # setRandomGenerator( mulberry32( 11 ) ), 300 × sample( p, n, c, uv ).
    geo = sampler_test_geometry(7, 40, 60; indexed=true, attributes=true)
    sampler, first_sample, sums = sampler_test_run(geo, :color, 11, 300)
    # Float32Array weights and distribution (MeshSurfaceSampler.js:101, 141).
    @test eltype(sampler.distribution) == Float32
    @test sampler.distribution[[1, 2, 3, 4, 60]] ==
          Float32[0.42825043201446533, 1.5273022651672363, 1.5273022651672363,
                  5.6392412185668945, 206.55601501464844]
    @test first_sample == (0.613160143942761, -0.40689906325418423, -1.650995125679155,
                           -0.03926017411275335, -0.9867046277874214, 0.15771054572070442,
                           0.6081407818868173, 0.4035223618161539, 0.7245180582217104,
                           0.61149554341177, 0.42139118273092857)
    # Left-to-right sums of each component over all 300 samples.
    @test sums == (84.08475134297173, 25.450304633808784, 53.625659764379584, 82.63393224363993,
                   42.629107600136095, 14.724845017287983, 176.4502278087261, 140.68501854372448,
                   166.32273310802137, 152.40012109688436, 150.06173746751801)

    # Area weighting on the same geometry, sampled through a Mesh.
    mesh = Mesh(geo, MeshBasicMaterial())
    s2 = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(mesh; random=mulberry32(12)))
    @test s2.distribution[[1, 2, 3, 4, 60]] ==
          Float32[0.5305164456367493, 2.4075663089752197, 2.4075663089752197,
                  6.163386344909668, 143.2672119140625]
    _, first_area, sums_area = sampler_test_run(geo, nothing, 12, 300)
    @test first_area == (-0.24282228421601537, -0.059627675738776476, -0.10433391838312747,
                         0.1472034424485926, -0.5077559583113564, -0.8488315694709995,
                         0.2140643029600097, 0.39072216440340224, 0.422899524035397,
                         0.3523339309986781, 0.670442759726375)
    @test sums_area == (61.196303859326505, 20.047453412721808, -6.132355939112054, 89.9646526980478,
                        10.26830347199861, 5.215801174896803, 144.16176590766196, 143.47943682786726,
                        158.89621827369237, 147.84223400274507, 145.6105595870079)

    # Unindexed triangle soup without normals, UVs or colors: face normals
    # (Triangle.getNormal) and the untouched default color and UV targets.
    soup = sampler_test_geometry(8, 0, 50; indexed=false, attributes=false)
    s3, first_soup, sums_soup = sampler_test_run(soup, nothing, 13, 300)
    @test s3.distribution[[1, 2, 3, 4, 50]] ==
          Float32[1.510787844657898, 1.510787844657898, 3.950138568878174,
                  6.85475492477417, 110.29103088378906]
    @test first_soup == (1.2572797892308212, 0.07976043515195677, -0.39622493481902227,
                         0.8737144199017632, 0.46537499281835976, 0.14159529835074736,
                         1.0, 1.0, 1.0, 0.0, 0.0)
    @test sums_soup == (-1.10230612979786, 25.214192179263257, -14.47255417358055, 11.16284397935456,
                        30.525732841486338, 20.10275682011904, 300.0, 300.0, 300.0, 0.0, 0.0)
    s3b = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(soup; random=mulberry32(13)))
    q = Diff3D.sampler_sample(s3b; color=Color3(0.1, 0.2, 0.3), uv=Vec2(0.5, 0.25))
    @test q.color == Color3(0.1, 0.2, 0.3) && q.uv == Vec2(0.5, 0.25)

    # One zero-area face: the `mid === 0` branch of the binary search still
    # returns it, and its face normal is (0, 0, 0) (Triangle.js:73-79).
    line = BufferGeometry([0.0, 0, 0, 1, 1, 1, 2, 2, 2], Float64[], Float64[], Int[], 3, 0)
    s4 = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(line; random=mulberry32(14)))
    @test s4.distribution == Float32[0.0]
    @test [Diff3D.sampler_sample(s4).position.x for _ in 1:3] ==
          [0.6376806763000786, 1.1858693368267268, 1.043395948363468]
    @test Diff3D.sampler_sample(s4).normal == Vec3(0.0, 0.0, 0.0)
end

@testset "MeshSurfaceSampler rejects inputs three.js turns into NaN or errors" begin
    geo = sampler_test_geometry(7, 40, 60; indexed=true, attributes=true)
    # Unbuilt (three.js: distribution is null) and empty geometry (NaN sample).
    @test_throws ArgumentError Diff3D.sampler_sample(Diff3D.MeshSurfaceSampler(geo))
    empty_sampler = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(BufferGeometry()))
    @test isempty(empty_sampler.distribution)
    @test_throws ArgumentError Diff3D.sampler_sample(empty_sampler)
    # Zero total weight over several faces: the search returns -1 in three.js.
    zero_weight = deepcopy(geo)
    set_attribute!(zero_weight, :w, zeros(40), 1)
    zs = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(zero_weight; weight_attribute=:w))
    @test all(iszero, zs.distribution)
    @test_throws ArgumentError Diff3D.sampler_sample(zs)
    # NaN weights.
    nan_weight = deepcopy(geo)
    w = ones(40)
    w[nan_weight.indices[4]] = NaN
    set_attribute!(nan_weight, :w, w, 1)
    @test_throws ArgumentError Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(nan_weight; weight_attribute=:w))
    # A missing weight attribute falls back to area weighting, as
    # `geometry.getAttribute( name )` returns undefined in three.js
    # (MeshSurfaceSampler.js:81, 121); short color data, and a vertex count
    # that `new Float32Array( count / 3 )` rejects.
    @test Diff3D.MeshSurfaceSampler(geo; weight_attribute=:missing).weight_attribute === nothing
    s = Diff3D.MeshSurfaceSampler(geo)
    @test Diff3D.sampler_set_weight_attribute!(s, :position) === s
    @test Diff3D.sampler_set_weight_attribute!(s, nothing) === s && s.weight_attribute === nothing
    bad_color = BufferGeometry(zeros(9), Float64[], Float64[], [1, 2, 3], 3, 1)
    set_attribute!(bad_color, :color, zeros(6), 2)
    @test_throws ArgumentError Diff3D.MeshSurfaceSampler(bad_color)
    @test_throws ArgumentError Diff3D.MeshSurfaceSampler(BufferGeometry(zeros(12), Float64[], Float64[], Int[], 4, 0))
    # Indices outside the vertices.
    @test_throws ArgumentError Diff3D.MeshSurfaceSampler(BufferGeometry(zeros(9), Float64[], Float64[], [1, 2, 4], 3, 1))

    sampler = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(geo; random=mulberry32(5)))
    @test (@inferred Diff3D.sampler_sample(sampler)).position isa Vec3{Float64}
    if allocation_checks_enabled()
        sampler_sample_count(sampler, 10)
        @test (@allocated sampler_sample_count(sampler, 1000)) == 0
    end
end

# ---------------------------------------------------------------------------
# utils/BufferGeometryUtils.js
# ---------------------------------------------------------------------------

audit_box() = BoxGeometry(width=1.3, height=0.7, depth=2.1, width_segments=2, height_segments=1,
                          depth_segments=3)

@testset "merge_attributes and the packed interleave conversions match three.js" begin
    box = audit_box()
    sphere = SphereGeometry(radius=0.8, width_segments=7, height_segments=5)
    @test box.n_vertices == 52 && sphere.n_vertices == 48
    # mergeAttributes([box.position, sphere.position]) with Float64Array data:
    # 300 values; entries 154-159 straddle the seam.
    merged = Diff3D.merge_attributes([BufferAttribute(box.positions, 3), BufferAttribute(sphere.positions, 3)])
    @test merged.item_size == 3 && length(merged.data) == 300
    @test merged.data[154:159] == [-0.65, -0.35, -1.05, 0.0, 0.8, 0.0]
    @test merged.data == vcat(box.positions, sphere.positions)
    # mergeAttributes returns null for mismatched item sizes or array types.
    @test_throws ArgumentError Diff3D.merge_attributes([BufferAttribute(box.positions, 3), BufferAttribute(box.uvs, 2)])
    @test_throws ArgumentError Diff3D.merge_attributes([BufferAttribute(box.positions, 3),
                                                        BufferAttribute(Float32.(box.positions), 3)])
    @test_throws ArgumentError Diff3D.merge_attributes(BufferAttribute{Float64}[])

    # interleaveAttributes([position, normal, uv]) of the box: stride 8,
    # offsets 0, 3, 6; InterleavedBuffer.array (416 values) begins and ends:
    packed = Diff3D.interleave_attributes([BufferAttribute(box.positions, 3),
                                           BufferAttribute(box.normals, 3), BufferAttribute(box.uvs, 2)])
    @test packed.stride == 8 && packed.offsets == [0, 3, 6] && packed.item_sizes == [3, 3, 2]
    @test length(packed.array) == 416
    @test packed.array[1:16] == [0.65, 0.35, 1.05, 1.0, 0.0, 0.0, 0.0, 1.0,
                                 0.65, 0.35, 0.35, 1.0, 0.0, 0.0, 0.3333333333333333, 1.0]
    @test packed.array[end-7:end] == [-0.65, -0.35, -1.05, 0.0, 0.0, -1.0, 1.0, 0.0]
    # deinterleaveAttribute recovers each attribute.
    @test Diff3D.deinterleave_attribute(packed, 1).data == box.positions
    @test Diff3D.deinterleave_attribute(packed, 2).data == box.normals
    uv = Diff3D.deinterleave_attribute(packed.array, 8, 6, 2)
    @test uv.item_size == 2 && uv.data == box.uvs
    # deinterleaveGeometry on a geometry holding the three interleaved attributes.
    rebuilt = Diff3D.deinterleave_geometry!(BufferGeometry(), packed, [:position, :normal, :uv])
    @test rebuilt.n_vertices == 52 && rebuilt.positions == box.positions &&
          rebuilt.normals == box.normals && rebuilt.uvs == box.uvs
    colored = Diff3D.deinterleave_geometry!(audit_box(), packed, [:audit_a, :audit_b, :audit_c])
    @test get_attribute(colored, :audit_c).data == box.uvs
    # Mismatches three.js cannot represent or would read past the buffer.
    @test_throws ArgumentError Diff3D.interleave_attributes([BufferAttribute(box.positions, 3),
                                                            BufferAttribute(sphere.positions, 3)])
    @test_throws ArgumentError Diff3D.interleave_attributes([BufferAttribute(zeros(10), 5)])
    @test_throws ArgumentError Diff3D.deinterleave_attribute(packed.array, 8, 6, 3)
    @test_throws ArgumentError Diff3D.deinterleave_attribute(packed.array[1:end-1], 8, 0, 3)
    @test_throws ArgumentError Diff3D.deinterleave_attribute(packed, 4)
    @test_throws ArgumentError Diff3D.deinterleave_geometry!(BufferGeometry(), packed, [:position, :uv, :normal])
    @test_throws ArgumentError Diff3D.deinterleave_geometry!(sphere, packed, [:position, :normal, :uv])
    @test_throws ArgumentError Diff3D.deinterleave_geometry!(BufferGeometry(), packed, [:position, :normal])
end

# ---------------------------------------------------------------------------
# utils/GeometryUtils.js and utils/SortUtils.js
# ---------------------------------------------------------------------------

flat_points(points) = reduce(vcat, [[p.x, p.y, p.z] for p in points])

@testset "Hilbert and Gosper curves match three.js GeometryUtils" begin
    # hilbert2D() (GeometryUtils.js:22-55): 16 points.
    @test flat_points(Diff3D.hilbert2d()) ==
          [-7.5, 0, -7.5, -2.5, 0, -7.5, -2.5, 0, -2.5, -7.5, 0, -2.5, -7.5, 0, 2.5, -7.5, 0, 7.5,
           -2.5, 0, 7.5, -2.5, 0, 2.5, 2.5, 0, 2.5, 2.5, 0, 7.5, 7.5, 0, 7.5, 7.5, 0, 2.5, 7.5, 0,
           -2.5, 2.5, 0, -2.5, 2.5, 0, -7.5, 7.5, 0, -7.5]
    # hilbert2D( (0.3, -1.25, 2.5), 7.3, 3, 1, 2, 3, 0 ): 256 points.
    h2 = Diff3D.hilbert2d(Vec3(0.3, -1.25, 2.5), 7.3, 3, (1, 2, 3, 0))
    @test length(h2) == 256
    @test flat_points(h2)[1:6] == [-6.543749999999999, -1.25, 9.343750000000002,
                                   -6.543749999999999, -1.25, 8.43125]
    @test flat_points(h2)[end-2:end] == [-6.543749999999999, -1.25, -4.34375]
    @test foldl(+, flat_points(h2)) == 396.8000000000007
    # A negative iteration count returns the four corners.
    @test flat_points(Diff3D.hilbert2d(Vec3(1.0, 2.0, 3.0), 2, -2)) ==
          [0, 2, 2, 0, 2, 4, 2, 2, 4, 2, 2, 2]
    # hilbert3D() (GeometryUtils.js:75-121): 64 points, the first 8 shown.
    h3 = Diff3D.hilbert3d()
    @test length(h3) == 64
    @test flat_points(h3)[1:24] == [-7.5, 7.5, -7.5, -7.5, 2.5, -7.5, -2.5, 2.5, -7.5, -2.5, 7.5,
                                    -7.5, -2.5, 7.5, -2.5, -2.5, 2.5, -2.5, -7.5, 2.5, -2.5, -7.5,
                                    7.5, -2.5]
    h3a = Diff3D.hilbert3d(Vec3(-0.7, 0.1, 4.0), 3.3, 2, (7, 6, 5, 4, 3, 2, 1, 0))
    @test length(h3a) == 512
    @test flat_points(h3a)[1:6] == [2.1875, 2.9875000000000003, 1.1125000000000003,
                                    1.3624999999999998, 2.9875000000000003, 1.1125000000000003]
    @test foldl(+, flat_points(h3a)) == 1740.7999999999915
    # gosper() and gosper(0.37) (GeometryUtils.js:131-218): 2401 points.
    g = Diff3D.gosper()
    @test length(g) == 2401 && g[1] == Vec3(0.0, 0.0, 0.0)
    @test g[2] == Vec3(0.5000000000000001, -0.8660254037844386, 0.0)
    @test g[101] == Vec3(2.4999999999999893, -11.258330249197709, 0.0)
    @test g[end] == Vec3(10.49999999999977, -47.6313972081444, 0.0)
    gb = Diff3D.gosper(0.37)
    @test gb[2] == Vec3(0.18500000000000003, -0.3204293994002423, 0.0)
    @test gb[end] == Vec3(3.8849999999999065, -17.623616967013554, 0.0)
    @test_throws ArgumentError Diff3D.gosper(NaN)
    @test_throws ArgumentError Diff3D.hilbert2d(Vec3(0.0, 0.0, 0.0), Inf)
    @test_throws ArgumentError Diff3D.hilbert2d(Vec3(0.0, 0.0, 0.0), 1, 1, (0, 1, 2, 4))
    @test_throws ArgumentError Diff3D.hilbert3d(Vec3(0.0, 0.0, 0.0), 1, 40)
end

@testset "radix_sort! reproduces three.js SortUtils.radixSort" begin
    r = mulberry32(31)
    keys = [UInt32(floor(r() * 4294967296)) for _ in 1:3000]
    # Math.floor( r() * 4294967296 ) for the first three draws in Node.
    @test keys[1:3] == UInt32[2887318033, 3590360892, 3219767129]
    # radixSort( Uint32Array ) and { reversed: true }.
    sorted = Diff3D.radix_sort!(copy(keys))
    @test sorted[1:3] == UInt32[199990, 375065, 804677] && issorted(sorted)
    sorted_rev = Diff3D.radix_sort!(copy(keys); reversed=true)
    @test sorted_rev[1:3] == UInt32[4294637353, 4292579970, 4289997584] && issorted(sorted_rev; rev=true)
    # { get } over objects whose masked keys tie: three.js's order is the
    # stable order (first 12 original indices, 0-based, from Node).
    tied = [(k & 0xff0f00f0, i - 1) for (i, k) in enumerate(keys)]
    order = last.(Diff3D.radix_sort!(copy(tied); get=first))
    @test order[1:12] == [2479, 1337, 1863, 2398, 307, 390, 1460, 1838, 2420, 2207, 1730, 444]
    @test order == sortperm(first.(tied); alg=MergeSort) .- 1
    order_rev = last.(Diff3D.radix_sort!(copy(tied); get=first, reversed=true))
    @test order_rev[1:12] == [621, 1197, 1556, 1923, 1714, 2134, 2890, 570, 1279, 577, 872, 1107]
    @test order_rev == sortperm(first.(tied); alg=MergeSort, rev=true) .- 1
    @test last.(Diff3D.radix_sort!(tied[1:20]; get=first)) ==
          [3, 15, 6, 19, 10, 5, 4, 13, 12, 9, 0, 16, 14, 11, 2, 17, 8, 1, 18, 7]
    @test last.(Diff3D.radix_sort!(copy(tied); get=first, aux=similar(tied))) == order
    # Keys pass through `>>> 0`: negatives wrap, fractions truncate, NaN and
    # Infinity become 0 (order from Node).
    odd = Any[(-1, 0), (3.7, 1), (-2.5, 2), (NaN, 3), (Inf, 4), (4294967296 + 5, 5),
              (2^40 + 9, 6), (0, 7), (17, 8), (-4294967300, 9)]
    @test last.(Diff3D.radix_sort!(odd; get=first)) == [3, 4, 7, 1, 5, 6, 8, 9, 2, 0]
    @test Diff3D.radix_sort!(UInt32[]) == UInt32[]
    @test_throws ArgumentError Diff3D.radix_sort!(copy(keys); aux=UInt32[1, 2])
    @test_throws ArgumentError Diff3D.radix_sort!(["a", "b"])
    if allocation_checks_enabled()
        aux = similar(keys)
        work = copy(keys)
        Diff3D.radix_sort!(work; aux)
        copyto!(work, keys)
        # Only the 5×256 bin table is allocated.
        @test (@allocated Diff3D.radix_sort!(work; aux)) <= 8192
    end
end

# ---------------------------------------------------------------------------
# utils/CameraUtils.js and utils/SceneUtils.js
# ---------------------------------------------------------------------------

@testset "frame_corners! gives three.js's frameCorners projection and orientation" begin
    # PerspectiveCamera( 50, 1.5, 0.1, 100 ) at (0.3, 0.5, 4); frameCorners with
    # corners (-1,-0.5,0), (1.2,-0.4,0.1), (-1.1,0.9,0.05) (CameraUtils.js:34-80).
    proj = [3.5360793453722903, 0, 0, 0, 0, 5.550493906233996, 0, 0, -0.3827160493827161,
            -0.49049429657794663, -1.002002002002002, -1, 0, 0, -0.20020020020020018, 0]
    view = [0.9965079200052082, -0.07120188545089051, -0.04361486988553449, 0,
            0.06952782059593132, 0.9968263963124661, -0.0387687732315862, 0,
            0.0462368633243414, 0.03560094272544523, 0.9982959107133444, 0,
            -0.5186637395968937, -0.6194564034227468, -3.960714795271924, 1]
    for (estimate, fov_degrees) in ((false, 50.0), (true, 39.85509955025948))
        camera = PerspectiveCamera(fov=deg2rad(50), aspect=1.5, near=0.1, far=100.0)
        camera.position = Vec3(0.3, 0.5, 4.0)
        @test Diff3D.frame_corners!(camera, Vec3(-1.0, -0.5, 0.0), Vec3(1.2, -0.4, 0.1),
                                    Vec3(-1.1, 0.9, 0.05); estimate_view_frustum=estimate) === camera
        # Same matrices up to rounding of the view-offset encoding (measured 4.4e-16).
        @test isapprox(collect(projection_matrix(camera).e), proj; atol=1e-14)
        @test isapprox(collect(view_matrix(camera).e), view; atol=1e-14)
        @test camera.rotation_driven
        @test rad2deg(camera.fov) ≈ fov_degrees rtol = 1e-14
    end
    camera = PerspectiveCamera(near=0.1, far=10.0)
    camera.position = Vec3(0.0, 0.0, -1.0)  # behind the rectangle: mirrored frustum in three.js
    @test_throws ArgumentError Diff3D.frame_corners!(camera, Vec3(-1.0, -1.0, 0.0), Vec3(1.0, -1.0, 0.0),
                                                     Vec3(-1.0, 1.0, 0.0))
    camera.position = Vec3(0.0, 0.0, 3.0)
    @test_throws ArgumentError Diff3D.frame_corners!(camera, Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 0.0),
                                                     Vec3(-1.0, 1.0, 0.0))
end

function audit_knot_with_groups()
    knot = TorusKnotGeometry(radius=1.0, tube=0.3, tubular_segments=24, radial_segments=6)
    add_group!(knot, 1, 40, 1); add_group!(knot, 41, 60, 0); add_group!(knot, 101, 50, 1)
    add_group!(knot, 151, 80, 2); add_group!(knot, 231, knot.n_faces - 230, 0)
    return knot
end

@testset "SceneUtils mesh conversions match three.js" begin
    material = MeshBasicMaterial()
    instanced = InstancedMesh(audit_box(), material, 3)
    specs = (((1.0, 2.0, 3.0), (0.1, 0.2, 0.3), (1.0, 1.0, 1.0)),
             ((-0.5, 0.0, 2.0), (1.1, -0.4, 2.0), (2.0, 0.5, 1.5)),
             ((0.0, 0.0, 0.0), (0.0, 0.0, 0.0), (-1.0, 1.0, 1.0)))
    for (i, (p, r, s)) in enumerate(specs)
        set_instance_matrix!(instanced, i, mat4_compose(Vec3(p...), quat_from_euler(r...), Vec3(s...)))
    end
    instanced.position = Vec3(0.5, -1.0, 2.0)
    instanced.rotation = Euler(0.3, 0.0, -0.2)
    instanced.scale = Vec3(1.0, 2.0, 1.0)
    instanced.name = "inst"
    add!(instanced, Object3D())
    group = Diff3D.create_meshes_from_instanced_mesh(instanced)
    # SceneUtils.js:29-53: three meshes, then Group.copy adds the child's clone.
    @test group isa Group && group.name == "inst" && length(group.children) == 4
    @test all(c -> c isa Mesh && c.geometry === instanced.geometry && c.material === material,
              group.children[1:3]) && group.children[4] isa Object3D
    @test group.position == Vec3(0.5, -1.0, 2.0) && group.scale == Vec3(1.0, 2.0, 1.0)
    # mesh.matrixWorld after group.updateMatrixWorld(); three.js stores the
    # instance matrices in a Float32Array, hence the 1e-7 tolerance.
    worlds = ([1.0419935862308114, 0.45548924292406084, -0.025895381745242113, 0, 0.09151064816474991,
               1.7785592665408485, 0.7111548731045989, 0, 0.1558322053678609, -0.5091094218794736,
               0.8632750900727955, 0, 2.2747439010214863, 1.668816773374091, 5.965816576185054, 1],
              [-0.3087735833177388, 1.7955862584038569, 2.0980689742702707, 0, -0.3852183647019337,
               0.276744521967881, -0.19256199129211835, 0, -1.0617207680387595, -2.38001981444625,
               -0.0802433390963283, 0, 0.009966711079379187, -1.4961423828333353, 3.940028379098125, 1],
              [-0.9800665778412416, 0.18979606097868743, 0.05871080169382652, 0, 0.3973386615901224,
               1.8725867271683985, 0.579258955251031, 0, 3.469446951953614e-18, -0.2955202066613395,
               0.955336489125606, 0, 0.5, -1, 2, 1])
    for k in 1:3
        @test maximum(abs.(collect(compute_world_matrix(group.children[k]).e) .- worlds[k])) <= 1e-7
    end

    # createMeshesFromMultiMaterialMesh on the knot with five groups: mergeGroups
    # leaves materials 0, 1, 2 with 354, 270, 240 corners.
    materials = [MeshBasicMaterial(), MeshBasicMaterial(), MeshBasicMaterial()]
    multi = Mesh(audit_knot_with_groups(), materials)
    split = Diff3D.create_meshes_from_multi_material_mesh(multi)
    @test [c.material for c in split.children] == materials
    @test [c.geometry.n_vertices for c in split.children] == [354, 270, 240]
    @test [c.geometry.n_faces for c in split.children] == [118, 90, 80]
    firsts = ([-0.021267651174183236, 0.871357676493711, 0.15616367729664038],
              [1.2000091873831065, -0.002099963562919681, -0.001049999281065043],
              [0.7999981975664829, -0.0005769032749271781, 0.0008652395465320149])
    sums = (-259.40225594642567, 184.6899246896943, 74.71233125673025)  # left-to-right sums
    for k in 1:3
        @test split.children[k].geometry.positions[1:3] == firsts[k]
        @test foldl(+, split.children[k].geometry.positions) == sums[k]
    end
    @test multi.geometry.groups == [(1, 118, 0), (119, 90, 1), (209, 80, 2)]
    single = Mesh(audit_box(), material)
    @test Diff3D.create_meshes_from_multi_material_mesh(single) === single
    # SceneUtils.js:92,124: `new Mesh( geometry, materials[ 2 ] )` with only two
    # materials passes undefined, so Mesh.js:47 uses a new MeshBasicMaterial.
    short = Diff3D.create_meshes_from_multi_material_mesh(Mesh(audit_knot_with_groups(), materials[1:2]))
    @test [c.material for c in short.children[1:2]] == materials[1:2]
    @test short.children[3].material isa MeshBasicMaterial &&
          all(m -> m !== short.children[3].material, materials)

    shared = audit_box()
    multi_object = Diff3D.create_multi_material_object(shared, materials)
    @test length(multi_object.children) == 3 &&
          all(k -> multi_object.children[k].geometry === shared &&
                   multi_object.children[k].material === materials[k], 1:3)
end

@testset "reduce_vertices, sort_instanced_mesh! and traversal iterators match three.js" begin
    material = MeshBasicMaterial()
    sphere = SphereGeometry(radius=0.8, width_segments=7, height_segments=5)
    r = lcg_unit(5)
    for t in 0:1
        set_attribute!(sphere, Symbol("morphPosition$t"), [(r() - 0.5) * 0.4 for _ in 1:3sphere.n_vertices], 3)
        set_attribute!(sphere, Symbol("morphNormal$t"), [(r() - 0.5) * 0.2 for _ in 1:3sphere.n_vertices], 3)
    end
    root = Group()
    root.position = Vec3(1.0, 0.5, -2.0); root.rotation = Euler(0.2, 0.4, -0.1); root.scale = Vec3(1.5, 1.0, 0.5)
    box = Mesh(audit_box(), material); box.position = Vec3(0.0, 1.0, 0.0); box.rotation = Euler(0.7, 0.0, 0.3)
    add!(root, box)
    hidden = Mesh(audit_box(), material); hidden.visible = false; add!(root, hidden)
    morph = Mesh(sphere, material); morph.morph_target_influences = [0.3, -0.7]
    morph.position = Vec3(-1.0, 0.0, 0.5); add!(box, morph)
    points = PointsObject(audit_box(), PointsMaterial()); points.scale = Vec3(2.0, 2.0, 2.0); add!(root, points)
    sprite = Sprite(SpriteMaterial()); sprite.position = Vec3(3.0, 3.0, 3.0); sprite.scale = Vec3(2.0, 1.0, 1.0)
    add!(root, sprite)
    # reduceVertices( root, ( acc, v ) => [ acc0 + x + 2y + 3z, max x, min z, count ] ):
    # 52 box + 48 morphed sphere + 52 points + 4 sprite corners.
    reduced = Diff3D.reduce_vertices(root, (acc, v) -> (acc[1] + v.x + 2v.y + 3v.z, max(acc[2], v.x),
                                                         min(acc[3], v.z), acc[4] + 1), (0.0, -Inf, Inf, 0))
    @test reduced[4] == 156
    @test isapprox(reduced[1], -365.5478273159946; rtol=1e-14)
    @test isapprox(reduced[2], 7.4047189974109235; rtol=1e-14)
    @test isapprox(reduced[3], -3.838725458678653; rtol=1e-14)

    # sortInstancedMesh by floor(translation x), ties stable: the instance
    # y translations (original indices) end up as below.
    instanced = InstancedMesh(audit_box(), material, 8)
    xs = [2.5, 0.1, 2.9, -1.2, 0.7, 2.0, -1.9, 0.3]
    for i in 1:8
        set_instance_matrix!(instanced, i, mat4_translation(xs[i], Float64(i - 1), 0.0))
        set_instance_color!(instanced, i, Color3(i / 10, 0.0, 0.0))
    end
    Diff3D.sort_instanced_mesh!(instanced, (a, b) -> floor(get_instance_matrix(instanced, a).e[13]) -
                                                     floor(get_instance_matrix(instanced, b).e[13]))
    @test [get_instance_matrix(instanced, i).e[14] for i in 1:8] == [3, 6, 1, 4, 7, 0, 2, 5]
    @test [get_instance_color(instanced, i).r for i in 1:8] == [4, 7, 2, 5, 8, 1, 3, 6] ./ 10

    node(name) = (o = Object3D(); o.name = name; o)
    t, a, b, c, d, e, f = node("r"), node("a"), node("b"), node("c"), node("d"), node("e"), node("f")
    b.visible = false
    add!(t, a); add!(t, b); add!(a, c); add!(a, d); add!(b, e); add!(d, f)
    @test [x.name for x in Diff3D.traverse_generator(t)] == ["r", "a", "c", "d", "f", "b", "e"]
    @test [x.name for x in Diff3D.traverse_visible_generator(t)] == ["r", "a", "c", "d", "f"]
    @test [x.name for x in Diff3D.traverse_ancestors_generator(f)] == ["d", "a", "r"]
    @test isempty(collect(Diff3D.traverse_ancestors_generator(t)))
    # Children are read when the iteration moves past a node (generator laziness).
    seen = String[]
    for x in Diff3D.traverse_generator(t)
        push!(seen, x.name)
        x === c && add!(c, node("late"))
    end
    @test seen == ["r", "a", "c", "late", "d", "f", "b", "e"]
end

# ---------------------------------------------------------------------------
# utils/SkeletonUtils.js
# ---------------------------------------------------------------------------

function skel_bone(name, p, r=(0.0, 0.0, 0.0), s=(1.0, 1.0, 1.0))
    bone = Bone(name=name)
    bone.position = Vec3(Float64.(p)...); bone.rotation = Euler(Float64.(r)...); bone.scale = Vec3(Float64.(s)...)
    return bone
end

# SkinnedMesh at (p, r, s) holding the bone tree `root`, bound like
# three.js `mesh.bind( new Skeleton( bones ) )`.
function skel_mesh(bones, root, name, p, r, s)
    geometry = BoxGeometry()
    n = geometry.n_vertices
    mesh = SkinnedMesh(geometry, MeshBasicMaterial(), Skeleton(bones), fill((1, 1, 1, 1), n),
                       fill((1.0, 0.0, 0.0, 0.0), n); name=name)
    mesh.position = Vec3(Float64.(p)...); mesh.rotation = Euler(Float64.(r)...); mesh.scale = Vec3(Float64.(s)...)
    add!(mesh, root)
    bind_skeleton!(mesh, Skeleton(bones))
    return mesh
end

function skel_source()
    hip = skel_bone("sHip", (0, 1, 0)); spine = skel_bone("sSpine", (0, 0.5, 0), (0.05, 0, 0))
    head = skel_bone("sHead", (0, 0.4, 0.05)); arm = skel_bone("sArm", (0.3, 0.3, 0), (0, 0, -0.4), (1, 1.1, 1))
    add!(hip, spine); add!(spine, head); add!(spine, arm)
    return skel_mesh([hip, spine, head, arm], hip, "src", (0.5, 0, -0.3), (0, 0.3, 0), (1, 1, 1))
end

function skel_target()
    hips = skel_bone("tHips", (0, 0.9, 0.1)); chest = skel_bone("tChest", (0, 0.6, 0), (0.1, 0, 0))
    neck = skel_bone("tNeck", (0, 0.3, 0)); arm = skel_bone("tArmL", (0.25, 0.35, 0), (0, 0, -0.6))
    tail = skel_bone("tTail", (0, -0.2, -0.3), (0.4, 0, 0))
    add!(hips, chest); add!(chest, neck); add!(chest, arm); add!(hips, tail)
    return skel_mesh([hips, chest, neck, arm, tail], hips, "tgt", (-1, 0, 0), (0, -0.2, 0), (1.2, 1.2, 1.2))
end

function skel_pose_source!(source)
    hip, spine, head, arm = source.skeleton.bones
    hip.position = Vec3(0.1, 1.05, 0.2); hip.rotation = Euler(0.1, 0.4, -0.05)
    spine.rotation = Euler(0.3, -0.2, 0.1); head.rotation = Euler(-0.2, 0.5, 0.0)
    arm.rotation = Euler(0.2, 0.1, -1.1)
    return source
end

skel_quaternion(b) = quat_from_euler(b.rotation.x, b.rotation.y, b.rotation.z; order=b.rotation.order)

# Largest difference to three.js's [position, quaternion, scale] per bone; q
# and -q are the same rotation (Diff3D stores bone rotations as Euler angles).
function skel_state_error(mesh, expected)
    worst = 0.0
    for (bone, e) in zip(mesh.skeleton.bones, expected)
        q = skel_quaternion(bone)
        qv = [q.x, q.y, q.z, q.w]
        worst = max(worst, maximum(abs.([bone.position.x, bone.position.y, bone.position.z] .- e[1:3])),
                    min(maximum(abs.(qv .- e[4:7])), maximum(abs.(qv .+ e[4:7]))),
                    maximum(abs.([bone.scale.x, bone.scale.y, bone.scale.z] .- e[8:10])))
    end
    return worst
end

const SKEL_NAMES = Dict("tHips" => "sHip", "tChest" => "sSpine", "tNeck" => "sHead", "tArmL" => "sArm")

# Target bone states (position, quaternion, scale) after SkeletonUtils.retarget
# (SkeletonUtils.js:39-212) with the options shown.
const SKEL_RETARGET = Dict(
    "basic" => [
        [0.6546376902448285, 1.05, -0.13848472284101274, 0.041340270121566804, 0.34361004613136614, -0.02095538858709916, 0.9379680111565852, 1.0, 0.9999999999999999, 1.0],
        [-2.220446049250313e-16, 0.6000000000000008, 1.6653345369377348e-16, 0.14357217502739192, -0.10602051106179569, 0.034270798550482096, 0.9833474432563557, 0.9999999999999999, 1.0, 0.9999999999999999],
        [1.1102230246251565e-16, 0.2999999999999996, 1.3877787807814457e-17, -0.09672983749092602, 0.2461679699645254, -0.02469918254433168, 0.9640718953917106, 1.0, 1.0000000000000002, 1.0],
        [0.25, 0.34999999999999876, -2.7755575615628914e-17, 0.05901110499554271, 0.09451204095932493, -0.5151722615082256, 0.8498133351350803, 1.0, 1.0, 1.0],
        [0.0, -0.19999999999999984, -0.2999999999999999, 0.19866933079506122, 0.0, 1.770005747770547e-18, 0.9800665778412415, 0.9999999999999996, 0.9999999999999999, 0.9999999999999996]],
    "nopreserve" => [
        [1.8376205818730622, 0.7291666666666667, -0.7015988471422127, 0.03635302403792705, 0.5231061991074926, -0.028750719779830427, 0.8510063208994113, 0.8333333333333335, 0.8333333333333334, 0.8333333333333335],
        [-2.220446049250313e-16, 0.6000000000000008, 1.6653345369377348e-16, 0.14357217502739192, -0.10602051106179582, 0.03427079855048212, 0.9833474432563557, 1.0, 1.0000000000000002, 1.0],
        [1.1102230246251565e-16, 0.2999999999999996, 1.3877787807814457e-17, -0.09672983749092609, 0.2461679699645254, -0.024699182544331684, 0.9640718953917106, 1.0, 0.9999999999999999, 1.0000000000000002],
        [0.25, 0.34999999999999876, -2.7755575615628914e-17, 0.059011104995542615, 0.09451204095932497, -0.5151722615082256, 0.8498133351350803, 0.9999999999999998, 1.0, 0.9999999999999999],
        [0.0, -0.19999999999999984, -0.2999999999999999, 0.19866933079506122, 3.1441618158299645e-33, 8.850028738852732e-18, 0.9800665778412415, 1.0, 1.0, 0.9999999999999998]],
    "hipopts" => [
        [0.6037101521958628, 0.26, 0.24, 0.041340270121566804, 0.34361004613136614, -0.02095538858709916, 0.9379680111565852, 1.0, 0.9999999999999999, 1.0],
        [0.27486853364456876, 1.2661531947113547, -0.32772072104375116, 0.14357217502739192, -0.10602051106179569, 0.034270798550482096, 0.9833474432563557, 0.9999999999999999, 1.0, 0.9999999999999999],
        [0.0, 0.40000000000000036, 0.04999999999999982, -0.09672983749092602, 0.2461679699645254, -0.02469918254433168, 0.9640718953917106, 1.0, 1.0000000000000002, 1.0],
        [0.29999999999999993, 0.30000000000000027, -2.220446049250313e-16, 0.05901110499554271, 0.09451204095932493, -0.5151722615082256, 0.8498133351350803, 1.0, 1.0, 1.0],
        [-5.551115123125783e-17, -0.1999999999999999, -0.29999999999999993, 0.19866933079506122, 0.0, 1.770005747770547e-18, 0.9800665778412415, 0.9999999999999996, 0.9999999999999999, 0.9999999999999996]],
    "offsets" => [
        [0.6546376902448285, 1.05, -0.13848472284101274, 0.041340270121566804, 0.34361004613136614, -0.02095538858709916, 0.9379680111565852, 1.0, 0.9999999999999999, 1.0],
        [-2.220446049250313e-16, 0.6000000000000008, 1.6653345369377348e-16, 0.28890961975637486, -0.0997086508721388, 0.049729481601460464, 0.950850353742972, 0.9999999999999999, 0.9999999999999999, 0.9999999999999999],
        [1.1102230246251565e-16, 0.2999999999999996, 1.3877787807814457e-17, -0.23971276930210156, 0.23971276930210159, -0.06120871905481366, 0.9387912809451863, 1.0, 1.0000000000000004, 1.0000000000000002],
        [0.25, 0.34999999999999876, -2.7755575615628914e-17, 0.0043758510674956255, 0.10231986781440244, -0.3497103622542365, 0.9312433404378734, 1.0000000000000004, 1.0000000000000002, 1.0000000000000004],
        [0.0, -0.19999999999999984, -0.2999999999999999, 0.19866933079506122, 0.0, 1.770005747770547e-18, 0.9800665778412415, 0.9999999999999996, 0.9999999999999999, 0.9999999999999996]],
    "getname" => [
        [-1.0238403196954071, 1.0799999999999998, 0.11760798934094892, 0.0, -0.09983341664682815, 0.0, 0.9950041652780257, 1.2, 1.1999999999999997, 1.2],
        [-2.220446049250313e-16, 0.6000000000000008, 1.6653345369377348e-16, 0.1797377545753641, 0.32804697119921467, -0.060422970596687005, 0.9254342704328059, 0.8333333333333335, 0.8333333333333335, 0.8333333333333335],
        [1.1102230246251565e-16, 0.2999999999999996, 1.3877787807814457e-17, -1.387778780781446e-17, -1.387778780781446e-17, 6.93889390390723e-18, 1.0, 0.9999999999999999, 0.9999999999999999, 0.9999999999999998],
        [0.25, 0.34999999999999876, -2.7755575615628914e-17, 0.05901110499554269, 0.09451204095932488, -0.5151722615082256, 0.8498133351350803, 1.0, 0.9999999999999998, 0.9999999999999999],
        [0.0, -0.19999999999999984, -0.2999999999999999, 0.19866933079506127, 7.080022991082187e-18, 3.488398379338319e-18, 0.9800665778412415, 0.9999999999999998, 0.9999999999999999, 0.9999999999999994]],
    "nonames" => [
        [-1.0238403196954071, 1.0799999999999998, 0.11760798934094892, 0.0, -0.09983341664682815, 0.0, 0.9950041652780257, 1.2, 1.1999999999999997, 1.2],
        [-2.220446049250313e-16, 0.6000000000000008, 1.6653345369377348e-16, 0.049979169270678324, -6.947576565500136e-18, 1.1288363058275327e-18, 0.9987502603949663, 1.0000000000000002, 1.0000000000000004, 1.0],
        [1.1102230246251565e-16, 0.2999999999999996, 1.3877787807814457e-17, -6.938893903907228e-18, 6.938893903907227e-18, 8.673617379884035e-19, 1.0, 1.0000000000000002, 1.0, 1.0],
        [0.25, 0.34999999999999876, -2.7755575615628914e-17, -2.1789894920453256e-17, 0.0, -0.2955202066613395, 0.9553364891256061, 0.9999999999999994, 0.9999999999999998, 0.9999999999999999],
        [0.0, -0.19999999999999984, -0.2999999999999999, 0.19866933079506127, 7.080022991082187e-18, 3.488398379338319e-18, 0.9800665778412415, 0.9999999999999998, 0.9999999999999999, 0.9999999999999994]],
    "skeleton" => [
        [1.3284520261943518, 0.8750000000000001, -0.3870416758560917, 0.03904169292486563, 0.43553397839127606, -0.024977839340522064, 0.8989783130988794, 0.8333333333333334, 0.8333333333333334, 0.8333333333333335],
        [0.0, 0.6, 0.0, 0.14357217502739192, -0.10602051106179568, 0.0342707985504821, 0.9833474432563557, 1.0, 1.0, 1.0],
        [0.0, 0.3, 0.0, -0.09672983749092602, 0.2461679699645253, -0.024699182544331667, 0.9640718953917106, 1.0000000000000002, 1.0000000000000002, 1.0],
        [0.25, 0.35, 0.0, 0.05901110499554275, 0.09451204095932489, -0.5151722615082256, 0.8498133351350803, 1.0, 1.0000000000000002, 1.0],
        [0.0, -0.2, -0.3, 0.19866933079506127, 2.832009196432874e-17, -5.3100172433116404e-18, 0.9800665778412415, 1.0, 0.9999999999999999, 1.0]],
)

@testset "retarget! poses the target bones as three.js SkeletonUtils.retarget does" begin
    rotation(x, y, z) = mat4_rotation_from_quaternion(quat_from_euler(x, y, z))
    cases = (
        "basic" => (; names=SKEL_NAMES, hip="sHip"),
        "nopreserve" => (; names=SKEL_NAMES, hip="sHip", preserve_bone_matrix=false),
        # useTargetMatrix gives the "basic" result when the target matrix is held at identity.
        "basic" => (; names=SKEL_NAMES, hip="sHip", use_target_matrix=true),
        "hipopts" => (; names=SKEL_NAMES, hip="sHip", scale=0.8, hip_influence=Vec3(1.0, 0.5, 0.0),
                      hip_position=Vec3(0.1, -0.2, 0.3), preserve_bone_positions=false),
        "offsets" => (; names=SKEL_NAMES, hip="sHip",
                      local_offsets=Dict("tChest" => rotation(0.3, 0.0, 0.0), "tArmL" => rotation(0.0, 0.2, 0.4))),
        "getname" => (; get_bone_name=b -> get(Dict("tChest" => "sSpine", "tArmL" => "sArm"), b.name, nothing),
                      hip="sHip"),
        # Without names nothing is matched (getBoneName returns undefined,
        # SkeletonUtils.js:25), so the target is left in its bind pose.
        "nonames" => (; hip="sHip"),
    )
    for (key, options) in cases
        source = skel_pose_source!(skel_source())
        target = skel_target()
        @test Diff3D.retarget!(target, source; options...) === target
        # three.js matches up to rounding (measured 1.1e-15).
        @test skel_state_error(target, SKEL_RETARGET[key]) < 1e-13
    end
    # A Skeleton target uses the source world matrices (SkeletonUtils.js:66-69).
    source = skel_pose_source!(skel_source())
    target = skel_target()
    Diff3D.retarget!(target.skeleton, source; names=SKEL_NAMES, hip="sHip")
    @test skel_state_error(target, SKEL_RETARGET["skeleton"]) < 1e-13

    source = skel_pose_source!(skel_source())
    source.skeleton.bones[2].scale = Vec3(1.0, 0.0, 1.0)  # NaN rotation in three.js
    @test_throws ArgumentError Diff3D.retarget!(skel_target(), source; names=SKEL_NAMES, hip="sHip")
    @test_throws ArgumentError Diff3D.retarget!(Group(), source; names=SKEL_NAMES)
end

# The source clip of the three.js oracle: KeyframeTrack values are stored in
# Float32Array, so the inputs are rounded to Float32 the same way.
function skel_source_clip(source)
    hip, spine, _, arm = source.skeleton.bones
    f32(x) = Float64(Float32(x))
    q(x, y, z) = (p = quat_from_euler(Float64(x), Float64(y), Float64(z));
                  Quaternion(f32(p.x), f32(p.y), f32(p.z), f32(p.w)))
    t11 = [f32(i / 10) for i in 0:10]
    tracks = AbstractKeyframeTrack[
        KeyframeTrack(hip, :position, [0.0, 0.5, 1.0],
                      [Vec3(0.0, 1.0, 0.0), Vec3(f32(0.1), f32(1.05), f32(0.2)), Vec3(0.0, 1.0, f32(0.4))]),
        QuaternionKeyframeTrack(hip, :quaternion, [0.0, 0.5, 1.0], [q(0, 0, 0), q(0, 0.4, 0.1), q(0, 0.8, 0)]),
        QuaternionKeyframeTrack(spine, :quaternion, t11,
                                [q(0.3 * sin(2π * (i / 10)), 0, 0.1 * (i / 10)) for i in 0:10]),
        QuaternionKeyframeTrack(arm, :quaternion, [0.0, 1.0], [q(0, 0, -0.4), q(0.5, 0, -1.2)]),
    ]
    return AnimationClip("walk", tracks)
end

skel_track_values(t) = t.property === :position ? [[v.x, v.y, v.z] for v in t.values] :
                       [[v.x, v.y, v.z, v.w] for v in t.values]
skel_close(a, b, tol) = maximum(abs.(a .- b)) <= tol ||
                        (length(a) == 4 && maximum(abs.(a .+ b)) <= tol)

@testset "retarget_clip bakes the clip three.js SkeletonUtils.retargetClip bakes" begin
    # (first, middle, last) keyframe values of each track; three.js stores
    # them in Float32Array (SkeletonUtils.js:295-323), so they agree to
    # Float32 rounding (measured 5.6e-8).
    expected = Dict(
        "basic" => (11, 1.0, [
            ("tHips", :position, [0.5, 1.0, -0.30000001192092896], [0.6546376943588257, 1.0499999523162842, -0.13848471641540527], [0.618208110332489, 1.0, 0.08213455975055695]),
            ("tHips", :quaternion, [0.0, 0.14943812787532806, 0.0, 0.9887710809707642], [0.017137747257947922, 0.3424692749977112, 0.04694906622171402, 0.9381987452507019], [3.4519296310264735e-09, 0.5226871967315674, 9.456603500268557e-09, 0.8525245785713196]),
            ("tChest", :quaternion, [0.0, 0.0, 0.0, 1.0], [-3.9381796435034033e-11, -2.4023866229683222e-11, 0.024997396394610405, 0.9996874928474426], [-8.838815546141632e-08, 3.926696745537583e-09, 0.04997916519641876, 0.9987502694129944]),
            ("tNeck", :quaternion, [0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 0.0, 1.0], [0.0, 0.0, 0.0, 1.0]),
            ("tArmL", :quaternion, [0.0, 0.0, -0.19866932928562164, 0.9800665974617004], [0.10495728999376297, 0.07180514186620712, -0.38333067297935486, 0.9148145318031311], [0.20419126749038696, 0.13969476521015167, -0.5470890402793884, 0.7996779680252075])]),
        "fps" => (7, 1.0, [
            ("tHips", :position, [0.0, 0.0, 0.0], [0.15463769435882568, 0.04999995231628418, 0.1615152806043625], [0.11820809543132782, 9.999990169262674e-09, 0.3821345567703247])]),
        "trim" => (11, 0.5263158082962036, [
            ("tHips", :position, [0.5773188471794128, 1.024999976158142, -0.21924236416816711], [0.6536790132522583, 1.0486841201782227, -0.13267895579338074], [0.634505569934845, 1.0223684310913086, -0.01656356081366539]),
            ("tChest", :quaternion, [0.1421639770269394, -0.0017771422863006592, 0.012372695840895176, 0.9897642135620117], [-0.011595589108765125, 0.00034797206171788275, 0.025651678442955017, 0.9996036291122437], [-0.14206799864768982, 0.005517251789569855, 0.03841182962059975, 0.98909592628479]),
            ("tArmL", :quaternion, [0.05284005030989647, 0.03614982217550278, -0.29300403594970703, 0.9539653062820435], [0.10766670107841492, 0.07365874946117401, -0.38794994354248047, 0.9124018549919128], [0.16086162626743317, 0.11005135625600815, -0.477016419172287, 0.8570108413696289])]),
    )
    options = Dict("basic" => (; names=SKEL_NAMES, hip="sHip"),
                   "fps" => (; names=SKEL_NAMES, hip="sHip", fps=7, use_first_frame_position=true),
                   "trim" => (; names=SKEL_NAMES, hip="sHip", fps=20, trim=(0.25, 0.8)))
    second_times = Dict("basic" => 0.10000000149011612, "fps" => 0.1666666716337204, "trim" => 0.05263157933950424)
    for key in ("basic", "fps", "trim")
        source = skel_source()
        target = skel_target()
        rest = [(b.position, b.rotation, b.scale) for b in source.skeleton.bones]
        frames, duration, tracks = expected[key]
        clip = Diff3D.retarget_clip(target, source, skel_source_clip(source); options[key]...)
        @test clip.name == "walk"
        @test isapprox(clip.duration, duration; atol=1e-7)
        # Hip position track, then one quaternion track per matched bone, in bone order.
        @test [(t.target.name, t.property) for t in clip.tracks] ==
              [("tHips", :position), ("tHips", :quaternion), ("tChest", :quaternion),
               ("tNeck", :quaternion), ("tArmL", :quaternion)]
        @test all(t -> t.target in target.skeleton.bones && length(t.times) == frames, clip.tracks)
        @test isapprox(clip.tracks[1].times[2], second_times[key]; atol=1e-8)
        for (name, property, first, middle, last) in tracks
            track = only(filter(t -> t.target.name == name && t.property === property, clip.tracks))
            values = skel_track_values(track)
            @test skel_close(values[1], first, 2e-7)
            @test skel_close(values[frames ÷ 2 + 1], middle, 2e-7)
            @test skel_close(values[end], last, 2e-7)
        end
        # uncacheAction gives the source bones their original transforms back.
        @test [(b.position, b.rotation, b.scale) for b in source.skeleton.bones] == rest
    end
    source = skel_source()
    @test_throws ArgumentError Diff3D.retarget_clip(skel_target(), source, skel_source_clip(source);
                                                    names=SKEL_NAMES, fps=0.5)  # one frame: NaN times
    @test_throws ArgumentError Diff3D.retarget_clip(skel_target(), source, skel_source_clip(source);
                                                    names=SKEL_NAMES, fps=-1)
end

@testset "clone_skinned rebinds cloned skinned meshes to the cloned bones" begin
    root = Group()
    target = skel_target()
    add!(root, target)
    copied = Diff3D.clone_skinned(root)
    mesh = copied.children[1]
    # SkeletonUtils.js:392-429: a new skeleton of the cloned bones with the
    # same bind inverses and bind matrix.
    @test mesh isa SkinnedMesh && mesh.skeleton !== target.skeleton
    @test [b.name for b in mesh.skeleton.bones] == ["tHips", "tChest", "tNeck", "tArmL", "tTail"]
    @test all(i -> mesh.skeleton.bones[i] !== target.skeleton.bones[i], 1:5)
    @test mesh.skeleton.bones[1] === mesh.children[1]
    @test mesh.skeleton.bind_inverses == target.skeleton.bind_inverses
    @test isapprox(collect(mesh.bind_matrix.e),
                   [1.1760798934094898, 0, 0.23840319695407344, 0, 0, 1.2, 0, 0,
                    -0.23840319695407344, 0, 1.1760798934094898, 0, -1, 0, 0, 1]; atol=1e-15)
    # The copy is posed by its own bones.
    mesh.skeleton.bones[2].rotation = Euler(0.5, 0.0, 0.0)
    identity = collect(Mat4().e)
    @test isapprox(collect(skeleton_matrices(target.skeleton)[2].e), identity; atol=1e-12)
    @test !isapprox(collect(skeleton_matrices(mesh.skeleton)[2].e), identity; atol=1e-3)
    # Bones outside the cloned subtree cannot be rebound (three.js would
    # leave undefined entries in skeleton.bones).
    detached = skel_target()
    hips = detached.skeleton.bones[1]
    remove!(detached, hips)
    holder = Group()
    add!(holder, hips)
    @test_throws ArgumentError Diff3D.clone_skinned(detached)
end

# ---------------------------------------------------------------------------
# curves/CurveExtras.js
# ---------------------------------------------------------------------------

# Σ (i mod 7 + 1) x_i over a buffer rounded to Float32, as the oracle sums it.
weighted_checksum(a) = foldl((acc, (i, x)) -> acc + ((i - 1) % 7 + 1) * Float64(Float32(x)),
                             enumerate(a); init=0.0)

@testset "CurveExtras curves match three.js" begin
    # (getPoint(0.25), getPoint(0.123456789), getPoint(1.3), getPointAt(0.37),
    # getLength()) of each default-constructed curve (CurveExtras.js:14-424).
    expected = Dict(
        "GrannyKnot" => ([-10.0, 9.599999999999998, 7.999999999999998], [-26.374957585178063, -12.6753180862944, -15.426371963358271], [-20.9372716566431, 15.890323458294269, 16.028519939589046], [-30.380133068626165, -6.033930832953514, -1.159882652052937], 397.69912073150437),
        "HeartCurve" => ([80.0, 20.000000000000004, 0.0], [27.46556744155002, 57.77930540206973, 0.0], [68.8190960235587, -9.495934690622079, 0.0], [42.74522087396767, -35.616407799132574, 0.0], 510.77456253559876),
        "VivianiCurve" => ([0.0, 4.2862637970157365e-15, 70.0], [35.67869710604305, 34.99341895611586, 49.015213990933326], [6.684405196876828, -20.57248383023654, 66.57395614066075], [38.6669216109507, -34.807379762043894, 46.83284624313849], 534.7604127061843),
        "KnotCurve" => ([50.0, 6.123233995736768e-16, 10.000000000000004], [35.010867136380945, 32.624081042180144, 31.997472681644656], [47.55282581475768, 1.6844051968768339, -5.184066144360279], [36.680487078197245, 16.295127331746137, -17.59089795066156], 385.7905595922149),
        "HelixCurve" => ([9.184850993605149e-15, 30.0, 37.5], [-22.216321104814284, -20.160235032553153, 18.51851835], [-30.0, 1.543426355307618e-13, 195.0], [17.63355756877341, -24.270509831248997, 55.499999999999844], 953.3831743585994),
        "TrefoilKnot" => ([-19.999999999999996, 2.449293598294706e-15, -10.0], [0.2547554311064453, 13.135113517764491, 7.273736561053558], [-22.72542485937369, -16.510987627325214, -5.877852522924739], [-4.856573928204488, -28.214611356015432, 5.0528235890920286], 318.8697404854033),
        # three.js CurveExtras `TorusKnot` (Diff3D's name avoids the clash with TorusKnotGeometry).
        "TorusKnotCurve" => ([-5.5109105961630896e-15, -30.0, -2.4492935982947065e-15], [-6.867577095103837, 7.279206764382797, 0.38775399471131355], [18.680339887498945, -13.57206136586289, 9.510565162951533], [8.106568931595856, 6.13674852665481, 1.8221121987993727], 459.29955264679313),
        "CinquefoilKnot" => ([-20.000000000000004, 2.449293598294707e-15, 10.0], [0.24422546211259558, 12.592191478881778, -6.720078344184385], [-8.090169943749478, -5.877852522924726, -1.9606728399089415e-14], [-0.163976108537473, -26.962247231004536, -7.177755233538978], 408.0238858759856),
        "TrefoilPolynomialKnot" => ([20.0, -30.0, 18.0], [11.016801317762162, -39.278773332587264, 14.62087402604459], [231.68000000000006, 638.9760000000001, 607.0886400000003], [18.397533987923396, -19.72450866782736, 14.676207654733949], 248.86397654165444),
        "FigureEightPolynomialKnot" => ([-14.400000000000002, -36.0, 0.0], [2.313799442859232, -35.62335770010303, 0.331951470866383], [2691.5880960000018, 1145.2416000000003, 21893.60431104002], [-13.160392108654554, -37.087467328212696, -1.7378690336580092], 608.5021884781444),
        "DecoratedTorusKnot4a" => ([-22.00000000000001, 2.6942229581241784e-15, 14.0], [0.4648016419271688, 23.965033065009397, -9.408109681858138], [-27.506577808748226, -19.984698577944066, -2.744941975872518e-14], [2.444901330191245, -62.03133633115945, -8.87815953281476], 1044.153547490315),
        "DecoratedTorusKnot4b" => ([-40.0, 4.898587196589413e-15, 8.0], [0.7737992963899765, 39.8968593285919, 5.142300488157963], [-40.14183272437244, -29.16474862633384, -7.608452130361231], [-9.169498781648304, -54.219325955037625, 7.9960319010816505], 901.0193963512327),
        "DecoratedTorusKnot5a" => ([-3.673940397442059e-15, -20.0, -9.797174393178826e-15], [-22.680073146486023, 24.039474122874992, 1.5416991926360002], [38.83281572999745, -28.213692110038746, 6.274153087708613e-14], [34.71995119253421, 36.183756342446685, -1.0974373974798275], 1368.9229029381722),
        "DecoratedTorusKnot5c" => ([48.00000000000001, -1.1756609271814593e-14, -14.0], [-17.32603716767414, 0.6723296369841563, -11.229725583778343], [8.65247584249856, 26.629582456264288, 1.1660370673665248e-13], [-46.119893826878695, 0.058302176818196286, -9.852454959977777], 1589.6044516755119),
    )
    xyz(p) = [p.x, p.y, p.z]
    for (name, (p25, p_odd, p13, at37, len)) in expected
        curve = getfield(Diff3D, Symbol(name))()
        @test curve isa Curve{Vec3{Float64}}
        # Same operation order as three.js; Julia's cos and pow differ from
        # V8's in the last bit for some arguments (measured: cos 2/104, pow
        # 25/104 values), so the points agree to 1 ulp of the curve size.
        scale = maximum(abs, p13) + maximum(abs, p25)
        @test isapprox(xyz(Diff3D.get_point(curve, 0.25)), p25; atol=4e-16 * scale)
        @test isapprox(xyz(Diff3D.get_point(curve, 0.123456789)), p_odd; atol=4e-16 * scale)
        @test isapprox(xyz(Diff3D.get_point(curve, 1.3)), p13; atol=4e-16 * scale)
        @test isapprox(xyz(Diff3D.get_point_at(curve, 0.37)), at37; atol=1e-12 * scale)
        @test isapprox(Diff3D.get_length(curve), len; rtol=1e-14)
    end
    # Constructor scales (HeartCurve( 2.5 ), VivianiCurve( 10 ), FigureEightPolynomialKnot( 3 )).
    @test xyz(Diff3D.get_point(Diff3D.HeartCurve(2.5), 0.3)) == [34.40954801177935, -4.74796734531105, 0.0]
    @test xyz(Diff3D.get_point(Diff3D.VivianiCurve(10), 0.3)) ==
          [0.9549150281252627, -2.938926261462365, 9.510565162951536]
    @test xyz(Diff3D.get_point(Diff3D.FigureEightPolynomialKnot(3), 0.3)) ==
          [-63.42451200000001, -80.1792, 42.02053631999999]
    @test_throws ArgumentError Diff3D.TrefoilKnot(NaN)
    @test_throws ArgumentError Diff3D.get_point(Diff3D.GrannyKnot(), Inf)

    # TubeGeometry( new TrefoilKnot(), 40, 1.5, 6, true ): equal after the
    # Float32 rounding of three.js's attributes (Float32 checksums below).
    tube = TubeGeometry(Diff3D.TrefoilKnot(); tubular_segments=40, radius=1.5, radial_segments=6, closed=true)
    @test length(tube.positions) == 861 && length(tube.indices) == 1440
    @test weighted_checksum(tube.positions) == 982.5313989833048
    @test weighted_checksum(tube.normals) == 95.00416212011578
    @test weighted_checksum(tube.uvs) == 1243.6666684523225
    @test weighted_checksum(tube.indices .- 1) == 823371.0
    # ExtrudeGeometry( shape, { steps: 30, extrudePath: new CinquefoilKnot( 5 ),
    # bevelEnabled: false } ); Diff3D's triangulation=:earcut is that build.
    extruded = ExtrudeGeometry([Vec2(-1.0, -1.0), Vec2(1.0, -1.0), Vec2(0.0, 1.2)]; steps=30,
                               extrude_path=Diff3D.CinquefoilKnot(5), bevel_enabled=false,
                               triangulation=:earcut)
    corners = reduce(vcat, [extruded.positions[3i-2:3i] for i in extruded.indices])
    @test length(corners) == 1638
    @test weighted_checksum(corners) == 320.1199877858162
    @test Float32.(corners[1:6]) == Float32[15.999999046325684, 0.6413278579711914, -0.7672684192657471,
                                           15.0, -0.768221378326416, 0.9218654632568359]
end

# ---------------------------------------------------------------------------
# utils/GeometryCompressionUtils.js and utils/ColorUtils.js
# ---------------------------------------------------------------------------

# Normals with the encoders' edge cases (axes, a zero normal, atan2 near -π,
# a non-unit normal that wraps, negative z), then unit and non-unit random
# ones; random positions and UVs outside [-1, 1].
function compression_edge_geometry()
    r = lcg_unit(11)
    special = [(1.0, 0.0, 0.0), (-1.0, 0.0, 0.0), (0.0, 1.0, 0.0), (0.0, -1.0, 0.0), (0.0, 0.0, 1.0),
               (0.0, 0.0, -1.0), (0.0, 0.0, 0.0), (0.6, 0.8, 0.0), (-0.6, -0.8, 0.0), (-1.0, -1e-12, 0.0),
               (1.5, -2.0, 0.3), (0.577, 0.577, -0.577), (-0.3, 0.2, -0.9), (0.999, -0.04, -0.02)]
    normals = Float64[]
    for s in special
        append!(normals, s)
    end
    for k in 1:26
        v = [2r() - 1, 2r() - 1, 2r() - 1]
        isodd(k) && (v ./= sqrt(sum(abs2, v)))
        append!(normals, v)
    end
    n = length(normals) ÷ 3
    positions = [10r() - 5 for _ in 1:3n]
    uvs = [3r() - 1 for _ in 1:2n]
    return BufferGeometry(positions, normals, uvs, Int[], n, 0)
end

integer_checksum(a) = sum(((i - 1) % 7 + 1) * Int(x) for (i, x) in enumerate(a))

@testset "Geometry compression matches three.js GeometryCompressionUtils" begin
    knot = TorusKnotGeometry(radius=1.0, tube=0.3, tubular_segments=24, radial_segments=6)
    edge = compression_edge_geometry()
    # compressNormals( geometry, method ) attribute arrays, as checksums and
    # (edge geometry) leading entries (GeometryCompressionUtils.js:21-120).
    checksums = Dict(
        (:knot, :default) => 260807, (:knot, :oct1byte) => 1450, (:knot, :oct2byte) => 245830,
        (:knot, :angles) => 44324055, (:edge, :default) => 57524, (:edge, :oct1byte) => -344,
        (:edge, :oct2byte) => -109109, (:edge, :angles) => 10320451)
    eltypes = Dict(:default => UInt8, :oct1byte => Int8, :oct2byte => Int16, :angles => UInt16)
    for ((name, method), checksum) in checksums
        geometry = name === :knot ? knot : edge
        packed = Diff3D.compress_normals(geometry, method)
        @test eltype(packed.data) === eltypes[method]
        @test length(packed.data) == packed.item_size * geometry.n_vertices
        @test integer_checksum(packed.data) == checksum
    end
    @test Diff3D.compress_normals(edge, :default).data[1:42] ==
          [255, 128, 128, 0, 128, 128, 128, 255, 128, 128, 0, 128, 128, 128, 255, 128, 128, 0, 128, 128,
           128, 204, 230, 128, 51, 25, 128, 0, 127, 128, 63, 129, 166, 201, 201, 54, 89, 153, 13, 255, 122, 125]
    # (0, 0, -1) wraps to -128 in the Int8Array (127.5 ceils to 128).
    @test Diff3D.compress_normals(edge, :oct1byte).data[1:28] ==
          [127, 0, -127, 0, 0, 127, 0, -127, 0, 0, -128, -128, 0, 0, 55, 73, -54, -72, -127, 0, 50, -67,
           86, 85, -109, 101, 123, -7]
    @test Diff3D.compress_normals(edge, :oct2byte).data[1:28] ==
          [32767, 0, -32767, 0, 0, 32767, 0, -32767, 0, 0, -32768, -32768, 0, 0, 14043, 18725, -14043,
           -18724, -32767, 0, 12935, -17246, 21845, 21845, -28086, 25746, 31530, -1856]
    # (-1, -1e-12, 0): parseInt( 1.00…e-8 ) reads 1 (anglesEncode).
    @test Diff3D.compress_normals(edge, :angles).data[1:28] ==
          [32767, 32767, 65535, 32767, 49151, 32767, 16383, 32767, 32767, 65535, 32767, 0, 32767, 32767,
           42439, 32767, 9671, 32767, 1, 32767, 23095, 42597, 40959, 13860, 59402, 3276, 32350, 32112]
    # Inverse decoders reproduce unit normals to the quantization step.
    tolerances = Dict(:default => 0.006, :oct1byte => 0.021, :oct2byte => 8e-5, :angles => 7e-4)
    for (method, tol) in tolerances
        decoded = Diff3D.decode_normals(Diff3D.compress_normals(knot, method))
        @test maximum(abs.(decoded .- knot.normals)) <= tol
    end

    # compressPositions / compressUvs data and the decode matrices quantizedEncode
    # and quantizedEncodeUV build (GeometryCompressionUtils.js:407-527).
    for (geometry, position_sum, uv_sum, matrix) in (
            (knot, 66455126, 70723321,
             [4.94763390408725e-5, 0, 0, -1.4424411058425903, 0, 4.965133031063789e-5, 0, -1.6261155605316162,
              0, 0, 2.440874460333407e-5, -0.7998121380805969, 0, 0, 0, 1]),
            (edge, 14530462, 9769682,
             [0.00014318464876831083, 0, 0, -4.4242401123046875, 0, 0.00014144630865782598, 0, -4.858930587768555,
              0, 0, 0.00014998837685870607, -4.909678936004639, 0, 0, 0, 1]))
        packed = Diff3D.compress_positions(geometry)
        @test integer_checksum(packed.data) == position_sum
        @test collect(packed.decode_matrix.e) == matrix
        @test maximum(abs.(Diff3D.decode_positions(packed) .- geometry.positions)) <= maximum(matrix[[1, 6, 11]])
        uvs = Diff3D.compress_uvs(geometry)
        @test integer_checksum(uvs.data) == uv_sum
        @test uvs.normalized == (geometry === knot)
        @test maximum(abs.(Diff3D.decode_uvs(uvs) .- geometry.uvs)) <= 5e-5
    end
    @test collect(Diff3D.compress_uvs(edge).decode_matrix.e) ==
          [4.37968108495222e-5, 0, -0.9193439483642578, 0, 4.433924449502426e-5, -0.9428562521934509, 0, 0, 1]
    scaled = Diff3D.clone(knot)
    scaled.uvs = scaled.uvs .* 2.5 .- 0.3
    @test integer_checksum(Diff3D.compress_uvs(scaled).data) == 49696956
    @test knot.normals == TorusKnotGeometry(radius=1.0, tube=0.3, tubular_segments=24, radial_segments=6).normals

    @test_throws ArgumentError Diff3D.compress_normals(knot, :oct)
    @test_throws ArgumentError Diff3D.compress_normals(BufferGeometry([0.0, 0, 0], Float64[], Float64[], Int[], 1, 0))
    @test_throws ArgumentError Diff3D.compress_positions(BufferGeometry())
    bad = Diff3D.clone(knot)
    bad.positions[5] = NaN
    @test_throws ArgumentError Diff3D.compress_positions(bad)
end

@testset "color_from_kelvin matches three.js ColorUtils.setKelvin" begin
    # setKelvin( new Color(), k ).toArray() (ColorUtils.js:22-74).
    expected = [
        0 => (1.0, 0.05767092230852974, 0.0), 1000 => (1.0, 0.05767092230852974, 0.0),
        1500 => (1.0, 0.15070518072394382, 0.0), 1900 => (1.0, 0.22985416741107562, 0.0),
        2000 => (1.0, 0.24963514929018019, 0.004355451817145598),
        2700 => (1.0, 0.384996332512617, 0.09622815040414821),
        3500 => (1.0, 0.530398553914474, 0.2656410734124271),
        5000 => (1.0, 0.7759183875406719, 0.6167382259478024),
        6500 => (1.0, 0.9920793408468109, 0.9563375706713277), 6600 => (1.0, 1.0, 1.0),
        6601 => (1.0, 0.9701872310219943, 1.0), 7000 => (0.8930266958074644, 0.8890669704422056, 1.0),
        10000 => (0.5886807136699941, 0.7016148631853393, 1.0),
        25000 => (0.37073267025128454, 0.5386327786837365, 1.0),
        40000 => (0.31251278597569726, 0.4882520843444766, 1.0),
        50000 => (0.31251278597569726, 0.4882520843444766, 1.0),
        Inf => (0.31251278597569726, 0.4882520843444766, 1.0), -Inf => (1.0, 0.05767092230852974, 0.0)]
    for (kelvin, rgb) in expected
        c = Diff3D.color_from_kelvin(kelvin)
        @test (c.r, c.g, c.b) == rgb
    end
    @test_throws ArgumentError Diff3D.color_from_kelvin(NaN)
end

# ---------------------------------------------------------------------------
# Review additions. The oracle numbers come from three.js r186 under Node v26
# on the inputs shown; Float32 inputs are written out already rounded.
# ---------------------------------------------------------------------------

const REVIEW_SAMPLER_P = [0.0, 0.0, 0.0, 2.0, 0.0, 0.0, 0.0, 1.5, 0.0, 1.0, 1.0, 1.0, -1.0, 0.5, 2.0, 2.0, 2.0, -1.0]
const REVIEW_SAMPLER_N = [0.0, 0.0, 1.0, 0.20000000298023224, 0.0, 1.0, 0.0, 0.30000001192092896, 1.0, 1.0, 0.0, 0.0, 0.0, 1.0, 0.0, 0.5, 0.5, 0.5]
const REVIEW_SAMPLER_UV = [0.0, 0.0, 1.0, 0.0, 0.0, 1.0, 1.0, 1.0, 0.5, 0.25, 0.75, 0.5]
# 0-based, as three.js setIndex takes it; face 4 (0, 0, 1) has zero area.
const REVIEW_SAMPLER_IDX = [0, 1, 2, 1, 3, 2, 2, 3, 4, 0, 0, 1, 3, 5, 4]
# sampler.distribution, the first sample's (position, normal, uv) and the
# left-to-right sums of 40 samples, driven by MathUtils.seededRandom's mulberry32.
const REVIEW_SAMPLER = Dict(
    "indexed" => (seed=31, weight=nothing,
        dist=Float32[1.5, 2.7747550010681152, 4.45180606842041, 4.45180606842041, 6.128856658935547],
        first=[-0.33526694355532527, 0.7892237360356376, 1.4215525279287249, 0.3566888745743232, 0.9045082588310327, 0.23374742022395992, 0.5431427921866998, 0.5607951321289875],
        sums=[21.296766066923738, 38.967471014824696, 23.057483980199322, 19.810517094596715, 15.842480222003573, 21.754848302209417, 23.112647925911006, 26.36240832635667]),
    "unindexed" => (seed=32, weight=nothing,
        dist=Float32[1.5, 2.7747550010681152, 4.45180606842041, 4.45180606842041, 6.128856658935547],
        first=[1.1568799240048975, 0.818666712846607, 0.7453066234011203, 0.9512064062444417, 0.017745400651739896, 0.3080445965688135, 0.9510932737030089, 0.7942133496981114],
        sums=[20.470267954515293, 36.92655997059774, 23.607913193060085, 18.707132488155693, 16.801349185633676, 20.514026649875394, 23.08050890895538, 24.28881626634393]),
    # setWeightAttribute( 'no_such_attribute' ): getAttribute returns undefined
    # and build() weights by area alone (MeshSurfaceSampler.js:81, 121).
    "missing" => (seed=33, weight=:no_such_attribute,
        dist=Float32[1.5, 2.7747550010681152, 4.45180606842041, 4.45180606842041, 6.128856658935547],
        first=[0.02033808804117143, 0.9504627368878573, 1.0990745262242854, 0.5978630380362102, 0.6888418176789648, 0.40994723802808175, 0.5597063071327284, 0.7303158904542215],
        sums=[15.241364327725023, 39.50070537638385, 23.578258842462674, 15.70130432424028, 20.820475085056696, 20.434946050076544, 20.899175075814128, 23.26401615474606]),
    "uvweight" => (seed=34, weight=:uv,
        dist=Float32[1.5, 4.0495100021362305, 6.565086364746094, 6.565086364746094, 10.338451385498047],
        first=[0.05483136652037501, 1.3813748062821105, 0.23725038743577898, 0.13039984289004963, 0.34717575836135556, 0.928689869536902, 0.146040876978077, 0.954395244771149],
        sums=[24.86120195570402, 42.45942884217948, 18.64339656359516, 20.0561790525845, 14.481236542406558, 22.657398112292828, 23.020231547940057, 27.839468071528245]))

@testset "MeshSurfaceSampler falls back to area weighting and replays three.js sequences" begin
    for (label, c) in REVIEW_SAMPLER
        indexed = label != "unindexed"
        expand(a, k) = indexed ? copy(a) : reduce(vcat, [a[k * i + 1:k * i + k] for i in REVIEW_SAMPLER_IDX])
        n = indexed ? 6 : length(REVIEW_SAMPLER_IDX)
        geo = BufferGeometry(expand(REVIEW_SAMPLER_P, 3), expand(REVIEW_SAMPLER_N, 3), expand(REVIEW_SAMPLER_UV, 2),
                             indexed ? REVIEW_SAMPLER_IDX .+ 1 : Int[], n, indexed ? 5 : 0)
        sampler = Diff3D.MeshSurfaceSampler(geo; random=mulberry32(UInt32(c.seed)))
        @test Diff3D.sampler_set_weight_attribute!(sampler, c.weight) === sampler
        @test sampler.weight_attribute === (c.weight === :no_such_attribute ? nothing : c.weight)
        Diff3D.sampler_build!(sampler)
        @test sampler.distribution == c.dist
        sums = zeros(8)
        first = Float64[]
        for k in 1:40
            r = Diff3D.sampler_sample(sampler)
            v = [r.position.x, r.position.y, r.position.z, r.normal.x, r.normal.y, r.normal.z, r.uv.x, r.uv.y]
            k == 1 && (first = v)
            sums .+= v
        end
        @test first == c.first
        @test sums == c.sums
    end
    # Arrays changed in place after build() must not be read out of bounds.
    tri = BufferGeometry([0.0, 0, 0, 1, 0, 0, 0, 1, 0], Float64[], [0.0, 0, 1, 0, 0, 1], [1, 2, 3], 3, 1)
    stale = Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(tri))
    resize!(tri.uvs, 1)
    @test_throws ArgumentError Diff3D.sampler_sample(stale)
    @test_throws ArgumentError Diff3D.sampler_sample(Diff3D.sampler_build!(Diff3D.MeshSurfaceSampler(
        BufferGeometry([0.0, 0, 0, 1, 0, 0, 0, 1, 0], Float64[], Float64[], [1, 2, 3], 3, 1); random=() -> "x")))
end

# radixSort( array, { get } ) on 35 Float64 keys (the radix passes and the
# insertion sort both run): non-integer, negative and non-finite keys go
# through `key >>> 0` as in SortUtils.js.
const REVIEW_RADIX_KEYS = [NaN, Inf, 7.0, -0.5, -1.0, -0.5, Inf, -2147483648.0, 256.0, 7.0, Inf, Inf, NaN, -3.0, -2147483648.0, 4294967295.0, 256.0, 4294967295.0, Inf, Inf, 7.0, -3.0, 255.9, 0.0, 7.0, -1.0, -2147483648.0, -256.0, 7.0, -1.0, 255.9, 4294967295.0, 8589934597.0, -256.0, 7.0]
const REVIEW_RADIX_ORDER = [1, 2, 4, 6, 7, 11, 12, 13, 19, 20, 24, 33, 3, 10, 21, 25, 29, 35, 23, 31, 9, 17, 8, 15, 27, 28, 34, 14, 22, 5, 16, 18, 26, 30, 32]
const REVIEW_RADIX_ORDER_REV = [5, 16, 18, 26, 30, 32, 14, 22, 28, 34, 8, 15, 27, 9, 17, 23, 31, 3, 10, 21, 25, 29, 35, 33, 1, 2, 4, 6, 7, 11, 12, 13, 19, 20, 24]

@testset "radix_sort! on wild keys and checked aux buffers" begin
    tagged = [(k, i) for (i, k) in enumerate(REVIEW_RADIX_KEYS)]
    @test last.(Diff3D.radix_sort!(copy(tagged); get=first)) == REVIEW_RADIX_ORDER
    @test last.(Diff3D.radix_sort!(copy(tagged); get=first, reversed=true)) == REVIEW_RADIX_ORDER_REV
    keys = collect(UInt32, 100:-1:1)
    @test_throws ArgumentError Diff3D.radix_sort!(keys; aux=keys)
    @test_throws ArgumentError Diff3D.radix_sort!(keys; aux=view(keys, 1:100))
    @test_throws ArgumentError Diff3D.radix_sort!(collect(1:40); aux=Vector{Int32}(undef, 40))
end

# compressNormals on the poles, the octahedral seams and signed zeros
# (Float32 input, as three.js stores normals).
const REVIEW_NORMALS = [0.0, 0.0, 1.0, 0.0, 0.0, -1.0, -1.0, 0.0, 0.0, -1.0, -0.0, 0.0, 0.0, -1.0, 0.0, -0.0, -0.0, -1.0, -0.5, -0.5, -0.0, 0.6000000238418579, 0.0, -0.800000011920929, -0.0, 0.6000000238418579, -0.800000011920929, -0.7071067690849304, -9.999999717180685e-10, -0.7071067690849304, 1.0000000116860974e-7, 1.0000000116860974e-7, -1.0]
const REVIEW_NORMALS_ENCODED = Dict(
    :oct1byte => [0, 0, -128, -128, -127, 0, -127, 0, 0, -127, -128, -128, -63, -63, 127, 73, 73, 127, -127, -63, -128, -128],
    :oct2byte => [0, 0, -32768, -32768, -32767, 0, -32767, 0, 0, -32767, -32768, -32768, -16383, -16383, 32767, 18725, 18725, 32767, -32767, -16383, -32768, -32768],
    :angles => [32767, 65535, 32767, 0, 65535, 32767, 0, 32767, 16383, 32767, 0, 0, 8191, 32767, 32767, 6553, 49151, 6553, 0, 9597, 40959, 0])

@testset "Normal compression at poles and seams, deinterleave bounds" begin
    nv = length(REVIEW_NORMALS) ÷ 3
    geo = BufferGeometry(zeros(3nv), copy(REVIEW_NORMALS), Float64[], Int[], nv, 0)
    for (method, expected) in REVIEW_NORMALS_ENCODED
        @test Int.(Diff3D.compress_normals(geo, method).data) == expected
    end
    # The offset check must not overflow `offset + item_size`.
    @test_throws ArgumentError Diff3D.deinterleave_attribute(Float64[1, 2, 3, 4], 4, typemax(Int), 1)
    @test_throws ArgumentError Diff3D.deinterleave_attribute(Float64[1, 2, 3, 4], typemax(Int), 0, 1)
end

# A user colour map with unsorted stops through setColorMap( name, 9 ) and
# getColor, and Lut( 'blackbody', 0 ) (Lut.js:66-109, 159-176).
const REVIEW_LUT_UNSORTED = [0.005181516700061659, 0.014443843592229466, 0.02955683443236377, 0.05278555866791161, 0.26430127606598197, 0.15835667600373482, 0.04282601929660754, 0.4031123560535325, 0.12847805788982258, 0.03286647992530345, 0.5419234360410832, 0.09859943977591036, 0.04761904761904761, 0.04761904761904761, 1.0, 0.02290694055399938, 0.6807345160286337, 0.06872082166199814, 0.20634920634920634, 0.20634920634920634, 1.0, 0.012947401182695294, 0.8195455960161843, 0.038842203548085874, 0.36507936507936517, 0.36507936507936517, 1.0, 0.0029878618113912195, 0.9583566760037349, 0.008963585434173665, 0.5238095238095238, 0.5238095238095238, 1.0, 0.6825396825396824, 0.6825396825396824, 1.0, 0.8412698412698412, 0.8412698412698412, 1.0, 1.0, 1.0, 1.0]
const REVIEW_LUT_UNSORTED_GET = [0.005181516700061659, 0.014443843592229466, 0.02955683443236377, 0.03286647992530345, 0.5419234360410832, 0.09859943977591036, 0.02290694055399938, 0.6807345160286337, 0.06872082166199814, 0.20634920634920634, 0.20634920634920634, 1.0, 0.0029878618113912195, 0.9583566760037349, 0.008963585434173665]

@testset "Lut with unsorted user stops, zero count and oversized inputs" begin
    lut = Diff3D.Lut("rainbow", 9)
    Diff3D.lut_add_colormap!(lut, "review_unsorted", [(0.0, 0x102030), (0.7, 0x00ff00), (0.3, 0x0000ff), (1.0, 0xffffff)])
    Diff3D.lut_set_colormap!(lut, "review_unsorted", 9)
    @test reduce(vcat, [[c.r, c.g, c.b] for c in lut.lut]) == REVIEW_LUT_UNSORTED
    @test reduce(vcat, [(c = Diff3D.lut_get_color(lut, v); [c.r, c.g, c.b]) for v in (0, 0.31, 0.5, 0.69, 1)]) ==
          REVIEW_LUT_UNSORTED_GET
    @test reduce(vcat, [[c.r, c.g, c.b] for c in Diff3D.Lut("blackbody", 0).lut]) == [0.0, 0.0, 0.0, 1.0, 1.0, 1.0]
    @test_throws ArgumentError Diff3D.lut_add_colormap!(lut, "review_wide", [(0.0, typemax(UInt64))])
    @test_throws ArgumentError Diff3D.lut_set_colormap!(lut, "rainbow", 10^9)
end

# DecoratedTorusKnot4b( 15 ).computeFrenetFrames( 10, true ).normals[ 0, 3, 7, 10 ]
# and every 7th position of TubeGeometry( new TorusKnot( 4 ), 16, 0.5, 4, true ).
const REVIEW_KNOT_NORMALS = [-0.9999943953329904, -0.003010666427109223, -0.0014646468078554885, 0.9683509053949342, -0.24768346197551389, 0.030812768207922336, 0.9683502345048189, 0.24768210754031683, -0.030844723030840376, -0.9999943948212962, 0.003024661181202759, 0.0014358797755487929]
const REVIEW_TUBE_POSITIONS = [12.5, -0.0006266988348215818, 0.0002785329706966877, 5.390564918518066, 7.904394626617432, 0.30000069737434387, -3.181957960128784, -5.444456577301025, -4.237893581390381, -0.20306932926177979, -11.99997329711914, 4.014088153839111, 7.693813323974609, 3.1819725036621094, 0.000008609376891399734, -5.5792646408081055, 7.025248050689697, -4.014113426208496, -11.5, -6.765478701709071e-7, 4.237906455993652, -5.579264163970947, -2.545577049255371, -0.30000069737434387, 7.693816184997559, 5.5253777503967285, 0.000021657733668689616, -0.20306932926177979, 5.579266548156738, 3.5764458179473877, -3.181959867477417, -2.474853038787842, 0.00002183018841606099, 5.390564441680908, -7.904393196105957, 0.456905722618103, 12.5]

@testset "CurveExtras through Frenet frames, TubeGeometry and ForwardDiff" begin
    frames = compute_frenet_frames(Diff3D.DecoratedTorusKnot4b(15), 10, true)
    @test isapprox(reduce(vcat, [[n.x, n.y, n.z] for n in frames.normals[[1, 4, 8, 11]]]), REVIEW_KNOT_NORMALS;
                   atol=1e-12)
    tube = TubeGeometry(Diff3D.TorusKnotCurve(4); tubular_segments=16, radius=0.5, radial_segments=4, closed=true)
    # three.js stores the positions as Float32.
    @test isapprox(Float32.(tube.positions[1:7:end]), REVIEW_TUBE_POSITIONS; atol=4e-6)
    for curve in (Diff3D.TorusKnotCurve(), Diff3D.GrannyKnot(), Diff3D.HeartCurve(), Diff3D.DecoratedTorusKnot5c())
        f(t) = Diff3D.get_point(curve, t).y
        derivative = ForwardDiff.derivative(f, 0.3)
        h = 1e-6
        @test isapprox(derivative, (f(0.3 + h) - f(0.3 - h)) / 2h; rtol=1e-6, atol=1e-6)
        @test ForwardDiff.value(Diff3D.get_point(curve, ForwardDiff.Dual(0.3, 1.0)).y) === f(0.3)
    end
    @test_throws ArgumentError Diff3D.get_point(Diff3D.TorusKnotCurve(), ForwardDiff.Dual(Inf, 1.0))
end

@testset "frame_corners! with zoom, film offset, estimated frustum and a parent" begin
    # CameraUtils.frameCorners, then camera.projectionMatrix and matrixWorldInverse.
    cases = (
        (fov=35, aspect=0.6, near=1.5, far=40.0, pos=Vec3(-3.0, 0.2, 2.0), zoom=1.7, film=3.0,
         corners=(Vec3(-1.0, -1.0, -3.0), Vec3(1.0, -1.0, -3.5), Vec3(-1.0, 1.5, -3.0)), estimate=true, parent=nothing,
         proj=[4.235294117647059, 0.0, 0.0, 0.0, 0.0, 3.4925130005231946, 0.0, 0.0, 4.058823529411765, 0.040000000000000105, -1.077922077922078, -1.0, 0.0, 0.0, -3.116883116883117, 0.0],
         view=[0.9701425001453319, 0.0, 0.24253562503633302, 0.0, 0.0, 1.0, 0.0, 0.0, -0.24253562503633302, 0.0, 0.9701425001453319, 0.0, 3.395498750508662, -0.2, -1.2126781251816647, 1.0]),
        # Parent at (0.5, -1, 2) rotated by Euler( 0.3, -0.5, 0.2 ).
        (fov=70, aspect=2.0, near=0.05, far=1000.0, pos=Vec3(4.0, -2.0, 9.0), zoom=1.0, film=0.0,
         corners=(Vec3(-3.0, -2.0, 0.0), Vec3(3.0, -2.0, 0.0), Vec3(-3.0, 2.0, 0.0)), estimate=false,
         parent=(Vec3(0.5, -1.0, 2.0), Quaternion(0.11964726626912241, -0.25785889528426964, 0.05885678397816543, 0.9569374069273543)),
         proj=[3.0, 0.0, 0.0, 0.0, 0.0, 4.5, 0.0, 0.0, -1.3333333333333335, 1.0, -1.00010000500025, -1.0, 0.0, 0.0, -0.1000050002500125, 0.0],
         view=[0.8600893382050472, -0.1743487402881757, -0.47942553860420295, 0.0, 0.05094029267242067, 0.9644408213081466, -0.25934338005223073, 0.0, 0.5075937518217221, 0.19863639886585222, 0.8383866435942036, 0.0, -5.394291880073547, 2.6543423937205297, -10.696403897938534, 1.0]),
    )
    for c in cases
        camera = PerspectiveCamera(fov=deg2rad(c.fov), aspect=c.aspect, near=c.near, far=c.far,
                                   zoom=c.zoom, film_offset=c.film)
        camera.position = c.pos
        if c.parent !== nothing
            parent = Group()
            parent.position = c.parent[1]
            parent.rotation = euler_from_quaternion(c.parent[2], :XYZ)
            add!(parent, camera)
        end
        Diff3D.frame_corners!(camera, c.corners...; estimate_view_frustum=c.estimate)
        @test isapprox(collect(projection_matrix(camera).e), c.proj; rtol=1e-13, atol=1e-13)
        @test isapprox(collect(view_matrix(camera).e), c.view; atol=1e-13)
    end
end

@testset "Generators reject state and sizes that would escape as other errors" begin
    noise = Diff3D.SimplexNoise(random=mulberry32(UInt32(9)))
    noise.perm[1] = 10^6
    @test_throws ArgumentError Diff3D.simplex_noise(noise, 0.1, 0.2)
    @test_throws ArgumentError Diff3D.SimplexNoise(zeros(Int, 3))
    @test_throws ArgumentError Diff3D.hilbert2d(Vec3(0.0, 0.0, 0.0), 10, typemax(Int))
    @test_throws ArgumentError Diff3D.hilbert3d(Vec3(0.0, 0.0, 0.0), 10, big(10)^30)
    @test_throws ArgumentError Diff3D.hilbert2d(Vec3(1.7e308, 0.0, 0.0), 1e308, 0)
    @test_throws ArgumentError Diff3D.gosper(1e307)
    instanced = InstancedMesh(BoxGeometry(), MeshBasicMaterial(), 3)
    @test_throws ArgumentError Diff3D.sort_instanced_mesh!(instanced, (a, b) -> "x")
    source = skel_source()
    @test_throws ArgumentError Diff3D.retarget_clip(skel_target(), source, skel_source_clip(source);
                                                    names=SKEL_NAMES, hip="sHip", trim=(-1e300, 1e300))
end
