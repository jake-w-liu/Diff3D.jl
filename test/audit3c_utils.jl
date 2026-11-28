using Test, Diff3D

# Differential tests of the three.js r186 utility addons ported in
# src/utils_extra.jl. Every oracle number below was produced by running the
# named three.js file under Node v26 on the same inputs.

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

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
