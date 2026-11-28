using Test, Diff3D, SHA, Base64, ForwardDiff

# Oracles in this file come from three.js r186 (examples/jsm addons and
# build/three.module.js) run under Node on the same inputs. Inputs come from the
# xorshift32 generator below, which the Node scripts reproduce bit for bit
# (x ^= x << 13; x ^= x >>> 17; x ^= x << 5; value = x / 2^32), rounded to
# Float32 as a Float32BufferAttribute stores them. three.js computes in doubles
# and stores Float32 outputs, so each output buffer is compared through the
# SHA-256 of its Float32 bytes.

mutable struct ModXorshift
    x::UInt32
end
function (r::ModXorshift)()
    x = r.x
    x ⊻= x << 13
    x ⊻= x >> 17
    x ⊻= x << 5
    r.x = x
    return x / 4294967296
end
mod_rand(r, n, scale) = [Float64(Float32(r() * scale)) for _ in 1:n]
mod_sha32(data) = bytes2hex(sha256(reinterpret(UInt8, Float32.(collect(data)))))

@testset "tessellate_geometry matches TessellateModifier.js" begin
    # Case A: indexed geometry with position, normal, color, uv and uv1 (`:uv2`).
    r = ModXorshift(1234)
    nv = 7
    pos = mod_rand(r, 3nv, 2)
    nrm = mod_rand(r, 3nv, 1)
    col = mod_rand(r, 3nv, 1)
    uv = mod_rand(r, 2nv, 1)
    uv1 = mod_rand(r, 2nv, 1)
    # The last triangle (3, 3, 3) is degenerate and is never split.
    idx = [0, 1, 2, 2, 3, 0, 4, 5, 6, 1, 4, 6, 3, 3, 3] .+ 1
    geo = BufferGeometry(pos, nrm, uv, idx, nv, 5)
    set_attribute!(geo, :color, col, 3)
    set_attribute!(geo, :uv2, uv1, 2)
    out = Diff3D.tessellate_geometry(geo; max_edge_length=0.35, max_iterations=4)
    @test out.n_vertices == 195 && out.n_faces == 65 && out.indices == 1:195
    # new TessellateModifier(0.35, 4).modify(g), TessellateModifier.js:224-301.
    @test mod_sha32(out.positions) == "22f3c7476881bea14869a07613abf4ddb30ff4f7544c959f5cddd7223d23de34"
    @test mod_sha32(out.normals) == "37560f7cbeb7bf7d96402f0e09f89b286cbc46cd6311ed513c4e4b6ca1f37213"
    @test mod_sha32(get_attribute(out, :color).data) ==
          "361f8fab24dab8e5ba6478e0de8ceca47cdb6f4deffad3f21495e6902f422828"
    @test mod_sha32(out.uvs) == "01d449e2811b983e16dffa7802689892646d7c4653e0e5944720ad378bc40fa6"
    @test mod_sha32(get_attribute(out, :uv2).data) ==
          "692a14a62548ab29d0cffddcadf117c596e61d6feb2d9db5292c008f8ce40302"
    @test Float32.(out.positions[1:4]) == Float32[0.1548718810081482, 0.8642406463623047,
                                                  1.8712997436523438, 0.33041301369667053]
    # Defaults are three.js's (maxEdgeLength = 0.1, maxIterations = 6).
    out = Diff3D.tessellate_geometry(geo)
    @test out.n_vertices == 771
    @test mod_sha32(out.positions) == "5b7b6c5abf43162b253c8317e57c2d20fbf4b6b255ba29d0feab7d2f7a31c8c3"
    @test mod_sha32(out.normals) == "25539f429a85eb03ec854a9814f3afde609dd45ecf68df79758cb23f956fb36a"
    @test mod_sha32(get_attribute(out, :color).data) ==
          "466940617736ca840e844d19e0ad976c37b3bfbf982d81d5a31b79248f8a5dbe"
    @test mod_sha32(out.uvs) == "c963eca88dfdd011fc2796413f341507a080cc768ad60923e86b4be9b156b13d"
    @test mod_sha32(get_attribute(out, :uv2).data) ==
          "36b10342a36c42754a63200fcab1251caa9d45c545e70a26a1a617300eaac772"

    # Case B: unindexed triangle soup with positions and uvs only.
    r = ModXorshift(99)
    pos = mod_rand(r, 27, 3)
    uv = mod_rand(r, 18, 1)
    soup = BufferGeometry(pos, Float64[], uv, Int[], 9, 0)
    out = Diff3D.tessellate_geometry(soup; max_edge_length=0.5, max_iterations=6)
    @test out.n_vertices == 156 && isempty(out.normals) && !has_attribute(out, :color)
    @test mod_sha32(out.positions) == "38163f8f9bfa05d0bc12a7f10802f5c83b9fa3ef0da641f72d7b585758dfb066"
    @test mod_sha32(out.uvs) == "3a5d814957a8f2a90ffb027b87737887cfd4e20533a6d1a2e7209ae8a8533187"
    out = Diff3D.tessellate_geometry(soup; max_edge_length=0.5, max_iterations=0)
    @test mod_sha32(out.positions) == "5b22816a12dc1953ae26ebd0b1c5cec5a0ac67f9c4a899c07eb9385eabc6e7ba"
    @test mod_sha32(out.uvs) == "ca58f6c83a71758eb2a7f664d72ea94aedfa26788511053f97f20db14f6af808"
    @test out.positions == pos && out.positions !== pos

    # Robustness.
    empty = Diff3D.tessellate_geometry(BufferGeometry())
    @test empty.n_vertices == 0 && empty.n_faces == 0
    @test Diff3D.tessellate_geometry(soup; max_edge_length=Inf).positions == pos
    @test_throws ArgumentError Diff3D.tessellate_geometry(soup; max_edge_length=NaN)
    @test_throws ArgumentError Diff3D.tessellate_geometry(soup; max_edge_length=-1)
    @test_throws ArgumentError Diff3D.tessellate_geometry(soup; max_iterations=-1)
    bad = BufferGeometry(copy(pos), Float64[], Float64[], Int[], 9, 0)
    bad.positions[5] = Inf
    @test_throws ArgumentError Diff3D.tessellate_geometry(bad)
    @test_throws ArgumentError Diff3D.tessellate_geometry(
        BufferGeometry(pos[1:24], Float64[], Float64[], Int[], 8, 0))
    wide = BufferGeometry(copy(pos), Float64[], Float64[], Int[], 9, 0)
    set_attribute!(wide, :color, ones(36), 4)
    @test_throws ArgumentError Diff3D.tessellate_geometry(wide)
end

function mod_grid(seed, N, with_normals, with_color)
    r = ModXorshift(seed)
    pos = Float64[]
    for j in 0:(N - 1), i in 0:(N - 1)
        push!(pos, i, j, Float64(Float32(r() * 1.5)))
    end
    nv = N * N
    nrm = with_normals ? mod_rand(r, 3nv, 1) : Float64[]
    uv = mod_rand(r, 2nv, 1)
    col = with_color ? mod_rand(r, 3nv, 1) : nothing
    idx = Int[]
    for j in 0:(N - 2), i in 0:(N - 2)
        a = j * N + i
        b = a + 1
        c = a + N
        d = c + 1
        append!(idx, (a, b, d, a, d, c))
    end
    geo = BufferGeometry(pos, nrm, uv, idx .+ 1, nv, length(idx) ÷ 3)
    col === nothing || set_attribute!(geo, :color, col, 3)
    return geo
end
mod_shaI(data) = bytes2hex(sha256(reinterpret(UInt8, Int64.(collect(data)))))
mod_f32(s) = collect(reinterpret(Float32, base64decode(s)))

function mod_check_edge_split(out, oracle)
    @test out.n_vertices == oracle.n_vertices
    @test mod_shaI(out.indices .- 1) == oracle.index
    @test mod_sha32(out.positions) == oracle.position
    @test mod_sha32(out.uvs) == oracle.uv
    if oracle.color === nothing
        @test !has_attribute(out, :color)
    else
        @test mod_sha32(get_attribute(out, :color).data) == oracle.color
    end
    if oracle.normal === nothing
        @test isempty(out.normals)
    else
        # three.js accumulates computeVertexNormals sums in a Float32Array;
        # Diff3D sums in Float64, so recomputed normals agree to one Float32 ulp.
        @test length(out.normals) == length(oracle.normal)
        @test maximum(abs.(Float32.(out.normals) .- oracle.normal)) <= 1.2f-7
    end
end

# EdgeSplitModifier.js oracles (node/esplit.mjs): SHA-256 of the Float32/Int64 buffers,
# and the normals as base64 Float32 bytes.
const MOD_EDGE_SPLIT_A_KEEP =
    (n_vertices=175, index="cfbb519fd203e2a6eea90fc5c7b498fe9d4d1c48b35de36a57c8d65214056acb",
     position="9f75549e1c7ccddb47aaf31f18a446969f3ba0a06ea46a66e230b940a34c36ed",
     uv="fd58440abc74761228ac84fb9e81f10638b5a2cc8a695f107a6f627572319ed2",
     color="39bf4476df734066a675a3b333ffb0686c253c095ef2fda06496479b3a1f66ca",
     normal=mod_f32("V5piP4AnID9ZkTQ/VZBZvrAe4b1DkXg/e+khP3suvT7D+h0/ixriPqMtbj9nsZk94B1PPHco" *
                    "UT4tIgg/OUD4PrPTCj87tts+salAP+loAz6WahQ/e0PoPVDSRT2DkDA/d5k/P6FaPz8TfwI/" *
                    "N3nJPgKVXz2ZQVg/L4cBP7nGaD80tkI/GyIDP34gSD+4G2k+3VKsvZtd970SNn0/sMLSPAfc" *
                    "VL25kX8/GtCNvtt5yz1zqnQ/D30RP9ZTCT6rjg4+eLIJP+obOT4imFM/nUoJPlJMID8aldU+" *
                    "ieWsPmA+UT+aEDo/0q0yPnBdPL0tzHs/1t/aPXUAJD6+NXs/qW60Po09Jz+1DUI/505hP6f5" *
                    "CD944H8+IV87P2u+Nj/UcYg7TtgxPxh5Oj+lmTY/5jRFPy9fzj5IJDg+aIcKP+STFz9nngk/" *
                    "dWBqP7Kj9T72YfA+2b8AvylvAT8bdjM/7H0TP4tobz8jgGM+U/bbPDEgYT8UI/k7arbfPnit" *
                    "BT6dU/w9oVPcPrN9UD+sBCQ/OCPwOQLCUj+bDk0/Bk5VPzS8JD+sTvQ+65MDP1RfBT6nISU/" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAA1S8uv48p6z75LhI/1S8uv48p6z75LhI/TQGRPcGIp74mOnE/" *
                    "vdIpv0oQBD9uwwo/Y1NqPlC74z42rF0/sASjPmEZGD8gGT0/SAmOPmqcNr9mwiQ/A045vwXn" *
                    "tT7YaRc/eHg+PhTBOr9gfyg/A045vwXntT7YaRc/Y1NqPlC74z42rF0/jGFXPqDd677Svlw/" *
                    "eHg+PhTBOr9gfyg/81G3PelOPb9KzSo/Ml0ZP/QXGb/vTAg/9Fn7vtPI2D7T6kI/JoPjvs2T" *
                    "Qr5uHmA/JGXlPuw3q71q3WM/J1MRP6ZNc70RNFI/mdXlPg8TZz0fTWQ/JLCIvpDJDL/el0o/" *
                    "JLCIvpDJDL/el0o/Ft41Pxcmar56ZCo/uDRGv+yDCz6ROB4/uDRGv+yDCz6ROB4/"))
const MOD_EDGE_SPLIT_A_NOKEEP =
    (n_vertices=175, index="cfbb519fd203e2a6eea90fc5c7b498fe9d4d1c48b35de36a57c8d65214056acb",
     position="9f75549e1c7ccddb47aaf31f18a446969f3ba0a06ea46a66e230b940a34c36ed",
     uv="fd58440abc74761228ac84fb9e81f10638b5a2cc8a695f107a6f627572319ed2",
     color="39bf4476df734066a675a3b333ffb0686c253c095ef2fda06496479b3a1f66ca",
     normal=mod_f32("j/4vvgary70A53o/VZBZvrAe4b1DkXg/tciEPrcgIz/lyTk/zhpOPhzgLD9JpTU/+YT8Pm8b" *
                    "kr4DYFI/Y1NqPlC74z42rF0/82cqvh04uL6ABms/LKMKvmWwZr7Q/3Y/D3ECv5YgDz5gWVk/" *
                    "tciEPrcgIz/lyTk/5urePuA5qL6FkFY/ZPArPwKz4L4Ozxg/3VKsvZtd970SNn0/sMLSPAfc" *
                    "VL25kX8/GtCNvtt5yz1zqnQ/9a3Lviy3+j13xWg/X1yIvo0ZsTwUsXY/WS5xvukLTT68dXM/" *
                    "N3SqPcPO0b2awn0/0q0yPnBdPL0tzHs/1t/aPXUAJD6+NXs/BM36vjnArD6Myk0/nN8RvgjC" *
                    "sD4Oem0/FuhWPXIt2z3ULH4/foAJv0kDdT30ZFc/tlYmvu/2BL41Z3o//UdWPIIryb5MY2s/" *
                    "sbrSvn4rar7z2GE/2b8AvylvAT8bdjM/C8FgvZnIEj+1RFE/hTMGvylOG77yhFY/4EPovntg" *
                    "F755+2A/nby/vFp06L4dBGQ/V9A/vtPH5b5XsF8/pO4dP0AKRr35GEk/JLCIvpDJDL/el0o/" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAA1S8uv48p6z75LhI/1S8uv48p6z75LhI/TQGRPcGIp74mOnE/" *
                    "vdIpv0oQBD9uwwo/Y1NqPlC74z42rF0/sASjPmEZGD8gGT0/SAmOPmqcNr9mwiQ/A045vwXn" *
                    "tT7YaRc/eHg+PhTBOr9gfyg/A045vwXntT7YaRc/Y1NqPlC74z42rF0/jGFXPqDd677Svlw/" *
                    "eHg+PhTBOr9gfyg/81G3PelOPb9KzSo/Ml0ZP/QXGb/vTAg/9Fn7vtPI2D7T6kI/JoPjvs2T" *
                    "Qr5uHmA/JGXlPuw3q71q3WM/J1MRP6ZNc70RNFI/mdXlPg8TZz0fTWQ/JLCIvpDJDL/el0o/" *
                    "JLCIvpDJDL/el0o/Ft41Pxcmar56ZCo/uDRGv+yDCz6ROB4/uDRGv+yDCz6ROB4/"))
const MOD_EDGE_SPLIT_A_WIDE =
    (n_vertices=150, index="cb6c98b50ec7b1d825bf1ff3ce81aba6e1ee9c6a92a06b2c4f1cc1d5121b3675",
     position="66e79da8a4f31d16299e5af9220a76de2d518a3853936d90c6114f78d68717a3",
     uv="405923fff539d73fb99b5b769ca23162fa66f4cd887916b59bfe2958390fde87",
     color="69bf832ca234f1cea76252370b72d82bc5b49ec5280e930fa0a58f5ca088129c",
     normal=mod_f32("V5piP4AnID9ZkTQ/t2bePo00DD83kC4/e+khP3suvT7D+h0/ixriPqMtbj9nsZk94B1PPHco" *
                    "UT4tIgg/OUD4PrPTCj87tts+salAP+loAz6WahQ/e0PoPVDSRT2DkDA/d5k/P6FaPz8TfwI/" *
                    "N3nJPgKVXz2ZQVg/L4cBP7nGaD80tkI/GyIDP34gSD+4G2k+MTW5PfpFPz+0m4M7uhbVPWrf" *
                    "kT7m4uA+OqIcP33tKT8Aykg/D30RP9ZTCT6rjg4+eLIJP+obOT4imFM/nUoJPlJMID8aldU+" *
                    "ieWsPmA+UT+aEDo/u10DPyO8Mz9MmU0/mlrxPs68dz/wKSA/qW60Po09Jz+1DUI/505hP6f5" *
                    "CD944H8+IV87P2u+Nj/UcYg7TtgxPxh5Oj+lmTY/5jRFPy9fzj5IJDg+aIcKP+STFz9nngk/" *
                    "dWBqP7Kj9T72YfA+AasKP/TtOj8VUwk/7H0TP4tobz8jgGM+U/bbPDEgYT8UI/k7arbfPnit" *
                    "BT6dU/w9oVPcPrN9UD+sBCQ/OCPwOQLCUj+bDk0/Bk5VPzS8JD+sTvQ+65MDP1RfBT6nISU/" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAA"))
const MOD_EDGE_SPLIT_D =
    (n_vertices=105, index="fb1f93cef0634b3230f98e7f996690ece82770d00c4259869c458caf22369d3e",
     position="002b0013cee8efa14b01ac39495191d318f9b65011f7322f014b504e9a3b0e9e",
     uv="0eec8ddc7c3ef0f97bc81b91e1b147f5275f98ea27bb42a3d300ff1a4e268869",
     color=nothing,
     normal=nothing)
const MOD_EDGE_SPLIT_C_SOUP =
    (n_vertices=175, index="a9d3f9b5b7171c86c82e58835b73d5e2b8730584246688b4a9945a269c3f6e8b",
     position="cd2997958df3a3e953f9e2a697c6516b363e70b5be94666bfa087cc6ee013ebc",
     uv="aee6b98cb3d1b990f906f971c3d2c4be70857ed586911a0553a73493a75d671d",
     color="e11e26891802838430a1bf82913cf1333cb9cb4368074aa9862996332b4f0d66",
     normal=mod_f32("j/4vvgary70A53o/VZBZvrAe4b1DkXg/LKMKvmWwZr7Q/3Y/82cqvh04uL6ABms/tciEPrcg" *
                    "Iz/lyTk/D3ECv5YgDz5gWVk/zhpOPhzgLD9JpTU/tciEPrcgIz/lyTk/+YT8Pm8bkr4DYFI/" *
                    "5urePuA5qL6FkFY/Y1NqPlC74z42rF0/ZPArPwKz4L4Ozxg/sMLSPAfcVL25kX8/3VKsvZtd" *
                    "970SNn0/GtCNvtt5yz1zqnQ/9a3Lviy3+j13xWg/X1yIvo0ZsTwUsXY/WS5xvukLTT68dXM/" *
                    "0q0yPnBdPL0tzHs/N3SqPcPO0b2awn0/1t/aPXUAJD6+NXs/BM36vjnArD6Myk0/nN8RvgjC" *
                    "sD4Oem0/FuhWPXIt2z3ULH4/tlYmvu/2BL41Z3o/foAJv0kDdT30ZFc//UdWPIIryb5MY2s/" *
                    "sbrSvn4rar7z2GE/2b8AvylvAT8bdjM/C8FgvZnIEj+1RFE/4EPovntgF755+2A/hTMGvylO" *
                    "G77yhFY/nby/vFp06L4dBGQ/V9A/vtPH5b5XsF8/pO4dP0AKRr35GEk/JLCIvpDJDL/el0o/" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAA1S8uv48p6z75LhI/1S8uv48p6z75LhI/sASjPmEZGD8gGT0/" *
                    "SAmOPmqcNr9mwiQ/TQGRPcGIp74mOnE/vdIpv0oQBD9uwwo/A045vwXntT7YaRc/eHg+PhTB" *
                    "Or9gfyg/Y1NqPlC74z42rF0/A045vwXntT7YaRc/Y1NqPlC74z42rF0/jGFXPqDd677Svlw/" *
                    "eHg+PhTBOr9gfyg/81G3PelOPb9KzSo/Ml0ZP/QXGb/vTAg/9Fn7vtPI2D7T6kI/JoPjvs2T" *
                    "Qr5uHmA/JGXlPuw3q71q3WM/J1MRP6ZNc70RNFI/mdXlPg8TZz0fTWQ/JLCIvpDJDL/el0o/" *
                    "JLCIvpDJDL/el0o/Ft41Pxcmar56ZCo/uDRGv+yDCz6ROB4/uDRGv+yDCz6ROB4/"))

@testset "edge_split_geometry matches EdgeSplitModifier.js" begin
    # A 6x6 height-field grid (seed 7) with normals, uvs and colors, two
    # triangles per cell; new EdgeSplitModifier().modify(g, angle, keep).
    grid = mod_grid(7, 6, true, true)
    keep = Diff3D.edge_split_geometry(grid; cutoff_angle=π * 0.25)
    mod_check_edge_split(keep, MOD_EDGE_SPLIT_A_KEEP)
    nokeep = Diff3D.edge_split_geometry(grid; cutoff_angle=π * 0.25, try_keep_normals=false)
    mod_check_edge_split(nokeep, MOD_EDGE_SPLIT_A_NOKEEP)
    # New vertices are numbered from length(index) (EdgeSplitModifier.js:240-251),
    # so vertices 37:150 are unreferenced zeros.
    @test keep.n_faces == 50 && all(iszero, keep.positions[3 * 36 + 1:3 * 150])
    @test all(>(150), setdiff(keep.indices, 1:36))
    # Kept normals are the input's, bit for bit (EdgeSplitModifier.js:278-294).
    kept = [i for i in 1:36 if keep.normals[3i-2:3i] != nokeep.normals[3i-2:3i]]
    @test !isempty(kept)
    @test all(keep.normals[3i-2:3i] == grid.normals[3i-2:3i] for i in kept)
    mod_check_edge_split(Diff3D.edge_split_geometry(grid; cutoff_angle=π * 0.6), MOD_EDGE_SPLIT_A_WIDE)
    # A 5x5 grid without normals or colors (seed 11).
    mod_check_edge_split(Diff3D.edge_split_geometry(mod_grid(11, 5, false, false);
                                                    cutoff_angle=π * 0.3), MOD_EDGE_SPLIT_D)
    # Unindexed input (three.js toNonIndexed) is merged first (EdgeSplitModifier.js:203-207);
    # Diff3D's to_non_indexed keeps the identity index and is treated the same.
    soup = to_non_indexed(mod_grid(7, 6, true, true))
    mod_check_edge_split(Diff3D.edge_split_geometry(soup; cutoff_angle=π * 0.25), MOD_EDGE_SPLIT_C_SOUP)
    bare = BufferGeometry(soup.positions, soup.normals, soup.uvs, Int[], soup.n_vertices, 0,
                          soup.attributes)
    mod_check_edge_split(Diff3D.edge_split_geometry(bare; cutoff_angle=π * 0.25), MOD_EDGE_SPLIT_C_SOUP)

    # Robustness.
    empty = Diff3D.edge_split_geometry(BufferGeometry(); cutoff_angle=1.0)
    @test empty.n_vertices == 0 && empty.n_faces == 0
    @test_throws ArgumentError Diff3D.edge_split_geometry(grid; cutoff_angle=NaN)
    @test_throws UndefKeywordError Diff3D.edge_split_geometry(grid)
    # An unreferenced vertex makes three.js iterate a hole of pointToIndexMap
    # and throw a TypeError (EdgeSplitModifier.js:211-215).
    unused = mod_grid(5, 3, false, false)
    unused.indices = [1, 2, 5, 1, 5, 4]
    unused.n_faces = 2
    @test_throws ArgumentError Diff3D.edge_split_geometry(unused; cutoff_angle=1.0)
    bad = mod_grid(7, 3, false, false)
    bad.positions[4] = NaN
    @test_throws ArgumentError Diff3D.edge_split_geometry(bad; cutoff_angle=1.0)
    @test_throws ArgumentError Diff3D.edge_split_geometry(
        BufferGeometry(zeros(12), Float64[], Float64[], Int[], 4, 0); cutoff_angle=1.0)
    # A degenerate triangle has a zero face normal, which never reaches the cutoff.
    flat = BufferGeometry([0.0, 0, 0, 1, 0, 0, 2, 0, 0, 0, 1, 0], Float64[], Float64[],
                          [1, 2, 3, 1, 2, 4], 4, 2)
    split = Diff3D.edge_split_geometry(flat; cutoff_angle=0.5)
    @test split.n_vertices == 8 && all(isfinite, split.positions)
end


# The rational parametrization keeps the torus inputs bit-identical with the
# Node script: each half circle uses t in [-1, 1) and (1 - t^2, 2t) / (1 + t^2).
function mod_circle(k, K)
    half = K ÷ 2
    h = k < half ? k : k - half
    t = -1 + 4 * h / K
    s = k < half ? 1.0 : -1.0
    return s * (1 - t * t) / (1 + t * t), s * 2 * t / (1 + t * t)
end

# An (N+1) x (M+1) torus whose last row and column repeat the first positions
# with different UVs (attribute seams, as three.js TorusGeometry has).
function mod_torus(N, M, seed, with_normals, with_uv)
    r = ModXorshift(seed)
    noise = [(r() - 0.5) * 0.1 for _ in 1:(3 * N * M)]
    pos = Float64[]
    nrm = Float64[]
    uv = Float64[]
    for j in 0:M, i in 0:N
        iu = i % N
        jv = j % M
        cu, su = mod_circle(iu, N)
        cv, sv = mod_circle(jv, M)
        o = 3 * (jv * N + iu)
        push!(pos, (2 + 0.7 * cv) * cu + noise[o + 1], (2 + 0.7 * cv) * su + noise[o + 2],
              0.7 * sv + noise[o + 3])
        push!(nrm, cv * cu, cv * su, sv)
        push!(uv, i / N, j / M)
    end
    f32(v) = Float64.(Float32.(v))
    idx = Int[]
    for j in 0:(M - 1), i in 0:(N - 1)
        a = j * (N + 1) + i
        b = a + 1
        c = a + N + 1
        d = c + 1
        append!(idx, (a, c, b, b, c, d))
    end
    return BufferGeometry(f32(pos), with_normals ? f32(nrm) : Float64[],
                          with_uv ? f32(uv) : Float64[], idx .+ 1, (N + 1) * (M + 1),
                          length(idx) ÷ 3)
end

function mod_check_simplify(out, n_vertices, n_index, index, position, normal, uv)
    @test out.n_vertices == n_vertices
    @test length(out.indices) == n_index && out.n_faces == n_index ÷ 3
    @test mod_shaI(out.indices .- 1) == index
    @test mod_sha32(out.positions) == position
    normal === nothing ? @test(isempty(out.normals)) : @test(mod_sha32(out.normals) == normal)
    uv === nothing ? @test(isempty(out.uvs)) : @test(mod_sha32(out.uvs) == uv)
end

@testset "simplify_geometry matches SimplifyModifier.js (meshoptimizer 1.1)" begin
    # await new SimplifyModifier().modify(g, count) under Node (node/simp.mjs);
    # SimplifyModifier.js:38-139 calls MeshoptSimplifier.simplifyWithAttributes
    # (normal weights 0.25, uv weights 0.5) or simplify, then compactMesh.
    t1 = mod_torus(24, 12, 5, true, true)
    mod_check_simplify(Diff3D.simplify_geometry(t1, 0.5 * t1.n_vertices), 170, 864,
                       "6d4c4d2891d1604128a6ea2966beafffea14ab7e2d61f35f77b1130536303056",
                       "1a773f6a21d15eff43c43d6906b337c1d1728f68a648f7512db0b6cb2fa9b7d2",
                       "80d9d93fdc2f1765464cf8c6cf937242d2fd2f942285380b588ef7119500f698",
                       "cc0e6e1d066fc6b202e66bdef92163c1234b6453ae744c3e9452356a20c90753")
    # Positions only, count above the vertex count: the target is 3 indices and
    # the closed torus stops at 2 triangles.
    mod_check_simplify(Diff3D.simplify_geometry(mod_torus(24, 12, 5, false, false), 3250), 4, 6,
                       "e4bca2b3c0f264f328cf5e075f82ea298e7454353823397882612b326d71d138",
                       "096faad2d72c3e3766ad256f535fb7b6661eface3039efbfc1978de906c7bcd5",
                       nothing, nothing)
    # A height-field grid with open borders.
    mod_check_simplify(Diff3D.simplify_geometry(mod_grid(3, 8, true, false), 20), 45, 198,
                       "412a088d5fa8a14b75ea20978557ed6fac4aadb7778278d331e79ae30b1f514d",
                       "37244274afc4f8b3903015928b48573160ffe680ed866f10fb4067cc5464a550",
                       "83638dada5e632b5232a95ad173aec7da763b4d56c63455e12d56dd863d5ad47",
                       "20ed50f2ad03096ade56e7eb0ba0d97cd3436fafd180b532a59cd6f6ce8b1d37")
    # Unindexed input is welded with mergeVertices first (SimplifyModifier.js:40).
    mod_check_simplify(Diff3D.simplify_geometry(to_non_indexed(mod_torus(16, 8, 9, false, true)), 60),
                       95, 462,
                       "d27b21c58be30cf6b65e1b987b12b9041ccd6175001cd936ab673615818ed57b",
                       "fa5da33acb52a8387b18d5b4b972aefed2c0c030abdef89229a6be685a38fda6",
                       nothing, "00bf98b77d9a803f18881c37b192ddcd526c768916e5bab888dbb9ff8674217c")
    # count = 0 removes nothing but compacts the vertices in first-use order.
    mod_check_simplify(Diff3D.simplify_geometry(t1, 0), 325, 1728,
                       "a5ee1d210367bc42f34fd0ba85c113985b537db2d92b7d150f9ba6b82fe5e3f8",
                       "c2b0c8d1069a630a5dddfaf8f6046136c96d10e431fb8137dfa3e31c1588c49b",
                       "66d658f4833ff8b1f25572232b0fed15d153f886a6d680a64560a145ec9f55f7",
                       "0cfa5eb6fb1faddec32aac0009712348a2459ce9fc7105d4bd4b287f7c3fc890")
    @test Diff3D.simplify_geometry(t1, -5).indices == Diff3D.simplify_geometry(t1, 0).indices
    # 20301 vertices, 40000 triangles: several collapse passes.
    big = mod_torus(200, 100, 17, true, true)
    mod_check_simplify(Diff3D.simplify_geometry(big, 15000), 5414, 31332,
                       "1d26f84e1883826f5ce797937c20d395075a903597c66803ee61565e94784f0c",
                       "c31b192e46b490d14f8d2db9df5a13b12d57a462136eb41594e60c6fe11143cc",
                       "2f7033bc61f1a4d505ddbd7b9c8eebdc9ff38fb5b9229007247ce29e79916bf9",
                       "59396da469a1357ab7cfb472ac0b1cf2b7410b600d18546b4697fb31ed4df797")

    # Robustness: three.js asserts target_index_count <= index count, so
    # geometry without triangles fails; NaN counts fail the same assertion.
    @test_throws ArgumentError Diff3D.simplify_geometry(BufferGeometry(), 1)
    @test_throws ArgumentError Diff3D.simplify_geometry(t1, NaN)
    bad = mod_torus(8, 4, 1, false, false)
    bad.positions[7] = Inf
    @test_throws ArgumentError Diff3D.simplify_geometry(bad, 4)
    huge = mod_torus(8, 4, 1, false, false)
    huge.positions[7] = 1e300
    @test_throws ArgumentError Diff3D.simplify_geometry(huge, 4)
    # Degenerate triangles (a collinear one and a point): three.js returns the
    # index [0, 1, 2] over vertices 0, 1 and 3 (node/simp2.mjs).
    degenerate = BufferGeometry([0.0, 0, 0, 1, 0, 0, 2, 0, 0, 0, 1, 0], Float64[], Float64[],
                                [1, 2, 3, 1, 2, 4, 1, 1, 1], 4, 3)
    out = Diff3D.simplify_geometry(degenerate, 10)
    @test out.indices == [1, 2, 3] && out.positions == [0.0, 0, 0, 1, 0, 0, 0, 1, 0]
end

function mod_mc_check(geo, count, position, normal, uv, color)
    @test geo.n_vertices == count && geo.n_faces == count ÷ 3 && geo.indices == 1:count
    @test mod_sha32(geo.positions) == position
    @test mod_sha32(geo.normals) == normal
    uv === nothing ? @test(isempty(geo.uvs)) : @test(mod_sha32(geo.uvs) == uv)
    color === nothing ? @test(!has_attribute(geo, :color)) :
        @test(mod_sha32(get_attribute(geo, :color).data) == color)
end

@testset "MarchingCubes matches MarchingCubes.js update()" begin
    # node/mc.mjs: new MarchingCubes(28, material, true, true, 100000), six balls
    # (MarchingCubes.js:478-576) with each colour form, three planes (600-794).
    mc = Diff3D.MarchingCubes(28; enable_uvs=true, enable_colors=true)
    @test mc.isolation == 80 && mc.delta == 2 / 28 && size(mc.field) == (28, 28, 28)
    Diff3D.reset!(mc)
    r = ModXorshift(2024)
    for i in 0:5
        x = Float64(Float32(0.25 + 0.5 * r()))
        y = Float64(Float32(0.25 + 0.5 * r()))
        z = Float64(Float32(0.25 + 0.5 * r()))
        strength = 1.2 / ((sqrt(6) - 1) / 4 + 1)
        if i == 1
            Diff3D.add_ball!(mc, x, y, z, strength, 12; color=Color3(0.2, 0.9, 0.4))
        elseif i == 2
            Diff3D.add_ball!(mc, x, y, z, strength, 12; color=[1.5, -0.3, 0.6])
        elseif i == 3
            Diff3D.add_ball!(mc, x, y, z, strength, 12; color=0xff8040)
        elseif i == 4
            Diff3D.add_ball!(mc, x, y, z, -strength * 0.5, 12)
        else
            Diff3D.add_ball!(mc, x, y, z, strength, 12)
        end
    end
    Diff3D.add_plane_y!(mc, 2, 12)
    Diff3D.add_plane_z!(mc, 2, 12)
    Diff3D.add_plane_x!(mc, 2, 12)
    geo = Diff3D.marching_cubes_geometry(mc)
    mod_mc_check(geo, 10233,
                 "5b96a8a4b4e8963f5805aa0ce3a4c1dcd545b628d83f0171453d563fd06c7cc6",
                 "a8aec1add0033f930f85141f15c531116b17b285e5da6b47503ea1335412bc58",
                 "396c7d7cc02c02666cbe34dfe9e7861d405f4ac8bc99fba3ea32a9ff88fc64f1",
                 "4bd09c46bc1c011875e75fa3c1601466137fd1b991f71418f618203dc5b65e09")
    @test Float32.(geo.positions[1:3]) == Float32[-0.0714285746216774, -0.5, -0.6469243168830872]
    @test Float32.(geo.normals[1:3]) == Float32[6.934791564941406, 11.69842529296875, 40.162376403808594]
    # material.flatShading = true averages the corner normals (MarchingCubes.js:452-468).
    mod_mc_check(Diff3D.marching_cubes_geometry(mc; flat_shading=true), 10233,
                 "5b96a8a4b4e8963f5805aa0ce3a4c1dcd545b628d83f0171453d563fd06c7cc6",
                 "6f9bef3279de0ef34644b4045512cd68513566c5df17a6f85855f936405a2f63",
                 "396c7d7cc02c02666cbe34dfe9e7861d405f4ac8bc99fba3ea32a9ff88fc64f1",
                 "4bd09c46bc1c011875e75fa3c1601466137fd1b991f71418f618203dc5b65e09")
    # blur(0.7), setCell(10, 12, 14, 300) (1-based here) and isolation 60 without a
    # reset: the cached normals stay stale, as in three.js (compNorm, 218-232).
    Diff3D.blur!(mc, 0.7)
    Diff3D.set_cell!(mc, 11, 13, 15, 300)
    mc.isolation = 60
    mod_mc_check(Diff3D.marching_cubes_geometry(mc), 8811,
                 "044f9ad2e0a5bf07da0e0f191fe47b948b023e76ae3d51a3775a425b8c6f656e",
                 "7e7b874dda6e521779aa0efb98e28934fef32a77c44649dc8420374b611909c1",
                 "c7f87f96acc0c4500791f6d1ed5a581604122acd35c91d189db1284bd1a4e2cc",
                 "41038a45298a34588a0be12cbfc486265af9c6a66a64364b0dce7ee136db920e")
    @test Diff3D.get_cell(mc, 11, 13, 15) === 300f0
    @test Diff3D.get_cell(mc, 6, 7, 8) === 123.71208190917969f0  # getCell(5, 6, 7)
    # Odd resolution, no uvs or colours, blur() with intensity 1.
    mc2 = Diff3D.MarchingCubes(17)
    Diff3D.add_ball!(mc2, 0.45, 0.5, 0.55, 0.6, 10)
    Diff3D.add_ball!(mc2, 0.6, 0.4, 0.5, 0.3, 10)
    Diff3D.blur!(mc2)
    mod_mc_check(Diff3D.marching_cubes_geometry(mc2), 180,
                 "db022804ea4b2a27052d1d9c4b7b3519aae2bec2da0a9f2d2d025543e6e1d5ab",
                 "9a171e7fa449a8d121e05cc02f91d702d86109a943739d8f7d6908c8a639859b",
                 nothing, nothing)
    # reset! clears the field and palette; nothing is polygonised.
    Diff3D.reset!(mc2)
    @test all(iszero, mc2.field) && Diff3D.marching_cubes_geometry(mc2).n_vertices == 0
    # The tables are three.js's (MarchingCubes.js:969-1259).
    @test length(Diff3D._MC_EDGE_TABLE) == 256 && length(Diff3D._MC_TRI_TABLE) == 4096
    @test Diff3D._MC_EDGE_TABLE[2] == 0x109 && Diff3D._MC_TRI_TABLE[17:20] == [0, 8, 3, -1]

    # Robustness.
    @test_throws ArgumentError Diff3D.MarchingCubes(0)
    @test_throws ArgumentError Diff3D.add_ball!(mc2, NaN, 0.5, 0.5, 1, 12)
    @test_throws ArgumentError Diff3D.add_ball!(mc2, 0.5, 0.5, 0.5, 1, -12)
    @test_throws ArgumentError Diff3D.add_ball!(mc2, 0.5, 0.5, 0.5, 1, 12; color=[1, 2])
    @test_throws ArgumentError Diff3D.add_plane_x!(mc2, -2, 12)
    @test_throws ArgumentError Diff3D.set_cell!(mc2, 0, 1, 1, 1.0)
    @test_throws ArgumentError Diff3D.set_cell!(mc2, 1, 1, 1, Inf)
    @test_throws ArgumentError Diff3D.get_cell(mc2, 18, 1, 1)
    # A ball with subtract = 0 covers the whole grid and stays finite.
    mc3 = Diff3D.MarchingCubes(8)
    Diff3D.add_ball!(mc3, 0.5, 0.5, 0.5, 0.01, 0)
    @test all(isfinite, mc3.field) && all(isfinite, mc3.palette)
end

@testset "marching_cubes on a sampled field is differentiable" begin
    # Against the three.js polygoniser: a MarchingCubes field that is below the
    # level in the outer layers gives the same triangles in the same order.
    mc = Diff3D.MarchingCubes(20)
    Diff3D.add_ball!(mc, 0.48, 0.52, 0.5, 0.6, 12)
    Diff3D.add_ball!(mc, 0.6, 0.45, 0.42, 0.4, 12)
    ref = Diff3D.marching_cubes_geometry(mc)
    h = mc.halfsize
    surf = Diff3D.marching_cubes(Float64.(mc.field), mc.isolation;
                                 origin=Vec3(-1.0, -1.0, -1.0), spacing=Vec3(1 / h, 1 / h, 1 / h))
    @test length(surf.faces) == ref.n_faces
    corners = [surf.vertices[v] for f in surf.faces for v in f]
    @test maximum(maximum(abs.((corners[k].x, corners[k].y, corners[k].z) .-
                               Tuple(ref.positions[3k-2:3k]))) for k in eachindex(corners)) < 1e-6
    # Shared vertices: each crossed edge appears once.
    @test length(surf.vertices) < length(corners) ÷ 3
    @test all(n -> abs(sqrt(n.x^2 + n.y^2 + n.z^2) - 1) < 1e-12, surf.normals)

    # Smooth analytic field: two Gaussian blobs on an 11^3 grid.
    blob(p, c, s) = exp(-((p[1] - c[1])^2 + (p[2] - c[2])^2 + (p[3] - c[3])^2) / s)
    field = [blob((i, j, k), (5.2, 5.7, 6.1), 6.0) + 0.7 * blob((i, j, k), (7.4, 4.9, 5.3), 4.0)
             for i in 1:11, j in 1:11, k in 1:11]
    perturb = [sin(0.3i + 0.7j - 0.2k) for i in 1:11, j in 1:11, k in 1:11]
    origin = Vec3(-1.0, 0.5, 2.0)
    spacing = Vec3(0.2, 0.25, 0.3)
    positions(t) = reduce(vcat, [[v.x, v.y, v.z] for v in
        Diff3D.marching_cubes(field .+ t .* perturb, 0.35; origin, spacing).vertices])
    base = Diff3D.marching_cubes(field, 0.35; origin, spacing)
    @test !isempty(base.faces)
    @test Diff3D.marching_cubes(field .+ 1e-5 .* perturb, 0.35; origin, spacing).faces == base.faces
    ad = ForwardDiff.derivative(positions, 0.0)
    h = 1e-6
    fd = (positions(h) .- positions(-h)) ./ (2h)
    @test maximum(abs.(ad .- fd)) < 1e-6
    @test maximum(abs.(ad)) > 1e-2
    # Derivative in the level itself.
    level_positions(l) = reduce(vcat, [[v.x, v.y, v.z] for v in Diff3D.marching_cubes(field, l).vertices])
    dl = ForwardDiff.derivative(level_positions, 0.35)
    @test maximum(abs.(dl .- (level_positions(0.35 + h) .- level_positions(0.35 - h)) ./ (2h))) < 1e-6

    @test_throws ArgumentError Diff3D.marching_cubes(zeros(1, 3, 3), 0.5)
    @test_throws ArgumentError Diff3D.marching_cubes(fill(NaN, 3, 3, 3), 0.5)
    @test_throws ArgumentError Diff3D.marching_cubes(field, 0.35; spacing=Vec3(0.0, 1.0, 1.0))
end

# Rings of points on a rational circle (angle doubling of (1 - t^2, 2t) / (1 + t^2))
# with noise, rounded to Float32 (Math.fround) in both scripts so that
# three.js's Float32 position buffer holds the input points exactly.
function mod_sections(seed, rows, columns, reverse)
    r = ModXorshift(seed)
    out = Vector{Vector{Vec3{Float64}}}()
    for i in 0:(rows - 1)
        radius = 1 + 0.5 * r()
        pts = Vec3{Float64}[]
        for j in 0:(columns - 1)
            t = -1 + 2 * j / columns
            c = (1 - t * t) / (1 + t * t)
            s = 2 * t / (1 + t * t)
            x = Float64(Float32(radius * (c * c - s * s) + 0.1 * (r() - 0.5)))
            z = Float64(Float32(radius * (2 * c * s) + 0.1 * (r() - 0.5)))
            y = Float64(Float32(i * 0.8 + 0.2 * (r() - 0.5)))
            push!(pts, Vec3(x, y, z))
        end
        reverse && reverse!(pts)
        push!(out, pts)
    end
    return out
end

function mod_check_loft(geo, oracle)
    @test geo.n_vertices == oracle.n_vertices
    @test length(geo.indices) == oracle.n_index && geo.n_faces == oracle.n_index ÷ 3
    @test mod_shaI(geo.indices .- 1) == oracle.index
    @test mod_sha32(geo.positions) == oracle.position
    @test mod_sha32(geo.uvs) == oracle.uv
    # computeVertexNormals sums in a Float32Array; Diff3D sums in Float64.
    @test maximum(abs.(Float32.(geo.normals) .- oracle.normal)) <= 1.2f-7
end

# LoftGeometry.js oracles (node/loft.mjs).
const MOD_LOFT_L1 =
    (n_vertices=60, n_index=270,
     index="d0408d278d4b894c9921c69889ff0cc32e2ee7a1ea1cff3281ad8577f2ff16ed",
     position="bc852e3e6eee2604ee69ec27712cf72338a697a270b2b6319d32e131fb7fc33b",
     uv="132217f7b483ca90ad6b6102cc8b8b967ee34a06e60b44f242b7a3f5b6cad9aa",
     normal=mod_f32("rTV+P/5/0j076G29fO1pP0G9xz1Q5ck+3bsDP8jIJj4Cglc/yqhFvv9AFD6hb3g/HbhOv5w/" *
                    "MD6RbxA/Ezl1vwXMKT4A/m++E9jivq10/D2cUmO/m8ttPv7BDD6rgHa/5sRHPwQCEj4V3xu/" *
                    "rTV+P/5/0j076G299H57PxPfJj7d1bq9hj9bP2DeFD5yn/0+MSTUPu68KT42GGU/wDGVvmW2" *
                    "Oj6JZnA/sUVivwhDRz6cw9k+m+1mv71KHz4aIc6+dcWkvmPyKz7tiW6/dDCyPgVuLD7NF2y/" *
                    "Qf1YP6A7AD7t/wO/9H57PxPfJj7d1bq9JIl/PwzCO72G1R+9mwBdP0BtIb2BzwA/HSnUPk+H" *
                    "B71C1Wg/sGSnvpLiPL2ypHE/zlpnv31MJr2VM9o+2y5rv7eGFL0JYsm+UCCpvpf3ibxyl3G/" *
                    "Du/GPi4j7bwVxWu/uWtRP54gejsEPBO/JIl/PwzCO72G1R+9Ljl/Pz8Nmj1B3qM8GfViP2mG" *
                    "uj3uOug+ljXBPppFVT2lsmw/51aavtUhbj0/o3M/YAVlvzIyXD33HuM+Y/Npv252fD1Td82+" *
                    "OjKgvrc/zj2nxnG/p2DCPoON8D3c6mq/GiJVP547xz1Omwu/Ljl/Pz8Nmj1B3qM8TPd/P/6F" *
                    "ezyqJ7M7jKFWP+4Olrs9hws/ZAzIPhzsZjsWpms/VpCcvhPKq7ymrXM/uAhsv72+SrxPIcY+" *
                    "86Jqv/Kg2zy+TMy+QaqlvgIQyDzoJXK/hQXNPu7HzryQfWq/7yVaP30vsLzI2gW/TPd/P/6F" *
                    "ezyqJ7M7k0RuP/VOur7s/RQ9Dl42PxkgyL5yNxU/hqWbPsoPxr6F314/XXTwvkqt0r6J9kc/" *
                    "J1drv8lPor5D0W4+PjpLvw41jb5Jvgq/YmMpvlDyor5X926/6U3/PpNawL4x+ke/pN5UPwXs" *
                    "vr4bztK+k0RuP/VOur7s/RQ9"))
const MOD_LOFT_L2 =
    (n_vertices=78, n_index=312,
     index="3a67070931124c73ea6391d3c104323fbe5a7d2a7ed1acc11811ef11fec5f193",
     position="9c5715cd64434f9f23053365d8e0bcc7e62f345247e25175755d44bda2ee9b5f",
     uv="45e95eac58f6e91077d7b3edc0027974316cd9d69aa3be60f7b63f4231e5ccc1",
     normal=mod_f32("rTV+P/5/0j076G29fO1pP0G9xz1Q5ck+3bsDP8jIJj4Cglc/yqhFvv9AFD6hb3g/HbhOv5w/" *
                    "MD6RbxA/Ezl1vwXMKT4A/m++E9jivq10/D2cUmO/m8ttPv7BDD6rgHa/5sRHPwQCEj4V3xu/" *
                    "rTV+P/5/0j076G299H57PxPfJj7d1bq9hj9bP2DeFD5yn/0+MSTUPu68KT42GGU/wDGVvmW2" *
                    "Oj6JZnA/sUVivwhDRz6cw9k+m+1mv71KHz4aIc6+dcWkvmPyKz7tiW6/dDCyPgVuLD7NF2y/" *
                    "Qf1YP6A7AD7t/wO/9H57PxPfJj7d1bq9JIl/PwzCO72G1R+9mwBdP0BtIb2BzwA/HSnUPk+H" *
                    "B71C1Wg/sGSnvpLiPL2ypHE/zlpnv31MJr2VM9o+2y5rv7eGFL0JYsm+UCCpvpf3ibxyl3G/" *
                    "Du/GPi4j7bwVxWu/uWtRP54gejsEPBO/JIl/PwzCO72G1R+9Ljl/Pz8Nmj1B3qM8GfViP2mG" *
                    "uj3uOug+ljXBPppFVT2lsmw/51aavtUhbj0/o3M/YAVlvzIyXD33HuM+Y/Npv252fD1Td82+" *
                    "OjKgvrc/zj2nxnG/p2DCPoON8D3c6mq/GiJVP547xz1Omwu/Ljl/Pz8Nmj1B3qM8TPd/P/6F" *
                    "ezyqJ7M7jKFWP+4Olrs9hws/ZAzIPhzsZjsWpms/VpCcvhPKq7ymrXM/uAhsv72+SrxPIcY+" *
                    "86Jqv/Kg2zy+TMy+QaqlvgIQyDzoJXK/hQXNPu7HzryQfWq/7yVaP30vsLzI2gW/TPd/P/6F" *
                    "ezyqJ7M7k0RuP/VOur7s/RQ9Dl42PxkgyL5yNxU/hqWbPsoPxr6F314/XXTwvkqt0r6J9kc/" *
                    "J1drv8lPor5D0W4+PjpLvw41jb5Jvgq/YmMpvlDyor5X926/6U3/PpNawL4x+ke/pN5UPwXs" *
                    "vr4bztK+k0RuP/VOur7s/RQ9OK0nPBrkf7/T09+8aXbRPnotaL8Gqs09iokGO2ROf7/2nZa9" *
                    "HnTuvS6JfL92Zuw9zX2xO5m6f784JTu9aHATPt8wfb9jgQc9iHTquSXQf7+ifhw9MyOVvRHH" *
                    "er9Nyz8+SHWoPn3DcL8IPK69xyaDPECxfz8GuT29ceSBPY+vdj+Q8YS+L6bvOjmAfj8SSN29" *
                    "P6kOPUQWfz/qZ529ivbcPEurfz83dDC9Wf/EPRFrfT+V/dS9nL9aPCj6fz/JTW259QuzvC1H" *
                    "fz81CpO9AA0UP1mxUD/iSwC9"))
const MOD_LOFT_L3 =
    (n_vertices=72, n_index=282,
     index="7b4a6ad5e8510ed952dfc1d899ad11090fd90d695b68a27186deaecf9aca9d34",
     position="ddf4434cee852dabc468bf5229707fb526b98d9b0a07e01401cff0b58e7e805a",
     uv="43a1310d8238e0bd02a1f54fd9c3c09d4c72ccb4daa783bbbc90d6a257afa670",
     normal=mod_f32("ozB8Pz8BwD3PhRM+fO1pP0G9xz1Q5ck+3bsDP8jIJj4Cglc/yqhFvv9AFD6hb3g/HbhOv5w/" *
                    "MD6RbxA/Ezl1vwXMKT4A/m++E9jivq10/D2cUmO/m8ttPv7BDD6rgHa/3q0qP7B2GD459Dq/" *
                    "zQl7P0HJGj42S/89hj9bP2DeFD5yn/0+MSTUPu68KT42GGU/wDGVvmW2Oj6JZnA/sUVivwhD" *
                    "Rz6cw9k+m+1mv71KHz4aIc6+dcWkvmPyKz7tiW6/dDCyPgVuLD7NF2y/jXwxP+dv+j0izzW/" *
                    "++h0P1kO17vQBpU+mwBdP0BtIb2BzwA/HSnUPk+HB71C1Wg/sGSnvpLiPL2ypHE/zlpnv31M" *
                    "Jr2VM9o+2y5rv7eGFL0JYsm+UCCpvpf3ibxyl3G/Du/GPi4j7bwVxWu/+88xPwj2U71+sTe/" *
                    "5Xl5P0ktyLx2VWQ+GfViP2mGuj3uOug+ljXBPppFVT2lsmw/51aavtUhbj0/o3M/YAVlvzIy" *
                    "XD33HuM+Y/Npv252fD1Td82+OjKgvrc/zj2nxnG/p2DCPoON8D3c6mq/lZ8pP85zST61ATm/" *
                    "2hN2Pyf18z1dnn4+jKFWP+4Olrs9hws/ZAzIPhzsZjsWpms/VpCcvhPKq7ymrXM/uAhsv72+" *
                    "SrxPIcY+86Jqv/Kg2zy+TMy+QaqlvgIQyDzoJXK/hQXNPu7HzryQfWq/wmIrP0e66r1q4zu/" *
                    "+pRZP/Udu74jVMI+Dl42PxkgyL5yNxU/hqWbPsoPxr6F314/XXTwvkqt0r6J9kc/J1drv8lP" *
                    "or5D0W4+PjpLvw41jb5Jvgq/YmMpvlDyor5X926/6U3/PpNawL4x+ke/xqgnPyDXxb6gQSa/" *
                    "OK0nPBrkf7/T09+8aXbRPnotaL8Gqs09iokGO2ROf7/2nZa9HnTuvS6JfL92Zuw9zX2xO5m6" *
                    "f784JTu9aHATPt8wfb9jgQc9iHTquSXQf7+ifhw9MyOVvRHHer9Nyz8+SHWoPn3DcL8IPK69" *
                    "xyaDPECxfz8GuT29ceSBPY+vdj+Q8YS+L6bvOjmAfj8SSN29P6kOPUQWfz/qZ529ivbcPEur" *
                    "fz83dDC9Wf/EPRFrfT+V/dS9nL9aPCj6fz/JTW259QuzvC1Hfz81CpO9AA0UP1mxUD/iSwC9"))
const MOD_LOFT_L4 =
    (n_vertices=54, n_index=198,
     index="10a362d54cea8de35f4466eefc8c3a49caf5144693ece5521124b2a04b32acab",
     position="e5b9a25e2ac7263d27396f79512ec7062b4e3109fb0db348333f76906363e777",
     uv="27fcf5ef6ae31a90bd654c47346e3004f4cafd42e53991647fa83f86c24f71f0",
     normal=mod_f32("0oc3v33jyL5FhhM/yoUmvinNw74s2Wg/K+Q0P8cVu75PIBs/stVmP44yvL5dIGm+f0csPja9" *
                    "o76Qs26/UgAUv49vor4OckC/CTZvv3iTr77bJsW90oc3v33jyL5FhhM/9FFAv1OZYb4CRh8/" *
                    "HwkvPf7iXL7Qu3k/iRdZP/l3Wb5Im/g+yblZPxhZSL6A+/m+nIYKPeZ6O74ahnu/wYkzv7xg" *
                    "XL4j+S2/PTl6v0NNWL6iMGW49FFAv1OZYb4CRh8/ePY+v2cI4j29Iyg/9edXPXqU7D2L7X0/" *
                    "p0RfPzQi9z1kwvI+9NdbP8ACnz0BpwG/mA8gPZrkmj0YEn+/1mE/v4sZ8T1zVSe/7Pl+v/Wq" *
                    "qz1ORf28ePY+v2cI4j29Iyg/5Xg2v/xiHD4aPy8/BAHCPZxrDz5fUHw/dz1aP3cp2z3c+wI/" *
                    "jGtbP0gDCT45sv6+4Lv6O2PGLj5tPHy/r3Y7v2IcET5QhSq/juR9v+YEAj5UVYc85Xg2v/xi" *
                    "HD4aPy8/RU05v5w+gTw8ljA/D6poPtuPYryBR3k/3AlwP/zB2jxQb7E+KVs7P2uutj2b8yy/" *
                    "OlPmvRYb4j0HzXy//3tQvw/umj0ASxO/ZnR8v0kdeD3DGB4+RU05v5w+gTw8ljA/i2tnvNrw" *
                    "f7//y4S8xGyZvmvwa78xeXy+s9bpu1Lwf7+wYKm8+9mmPb4Yf78yXqW88hPMPCXof7+Bpyk8" *
                    "c6oHPZnZf78tgg28Qa7wPTkvfb9f6re9pLpqvIy9fz880i69jGf1vHFEeT8eRme+2zxNvZWf" *
                    "fz/nx6m8aw8avmpLfD+BAaA9E3RSvVikfz9AHkw86ojru5r0fz9O94y82yO5Pe/mfj+bHqG8"))
const MOD_LOFT_L5 =
    (n_vertices=34, n_index=120,
     index="cb846ad7fbe035d6cdd87b03f7979670c3e6d0fef64a307ec337f7204bfb4b8f",
     position="0606025004cc1c864ac39fedaf5289d81f222f1c816476394aa27fc72a75191b",
     uv="75dbeae042a4ac748220ef849c86e3cde98f107fbd91a1f80435242256ec380a",
     normal=mod_f32("Cxh4P9Q2ej7dMgg9h+BCP8GTfT6FbRk/EBkmvvoThj5EjXM/eNxnv8wzmz5Pt5c+M8QKv5PV" *
                    "nz6Qu0e/dezhPtVGnz7oe1e/Cxh4P9Q2ej7dMgg9fEt4P/Fbdz7T9Po8+hD2Pu02gz5FslY/" *
                    "SgUBv29Vhz5fgFI/zLNqv0dLpD4SZnO+H5YfvgjUpD6xEG+/VqssP+eQoz7rYyq/fEt4P/Fb" *
                    "dz7T9Po8x+tSP1MREb9mJvY7rukNP3m31r5kCjg/f8vHvqWcl75zLl8/PFNrv/eSyb7ZUGc6" *
                    "U+Wgvo7JGr8DXTu/IF3pPg+II7+jrR6/x+tSP1MREb9mJvY77W9RPymi+L57s50+tA9oPm2T" *
                    "kb6Sem4/Sd9Nv6gEXb7fxQ0/xylAv2ix377axP2+bFlkPiyfGr9l4UO/Rfc/P9jCF7+xYZa+" *
                    "7W9RPymi+L57s50+KxdGPfFef7+tp0+9OkzZvSJgdr9HBYC+EJIrPQyMf7/12iy9g50kPX7I" *
                    "f7/kzxC87/OIPcVqf79D9Q+8KkCiPRowf782kPm7"))
const MOD_LOFT_L6 =
    (n_vertices=12, n_index=30,
     index="c6001b7aa923a954fd5c855f2df840b73ad17fd2ace639072f3e238fa4ee8ad9",
     position="d733e7248836d0468340003f32194f7b792f30bdd3f3d7056ebf9e823f05a0b3",
     uv="b3307c2d212bf89a376c8dc5ce3aa1bf27fdffbae85a4ed8a252e8c3badc0fd4",
     normal=mod_f32("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA" *
                    "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"))

@testset "LoftGeometry matches LoftGeometry.js" begin
    S = mod_sections(31, 6, 9, false)
    mod_check_loft(Diff3D.LoftGeometry(S), MOD_LOFT_L1)
    mod_check_loft(Diff3D.LoftGeometry(S; cap_start=true, cap_end=true), MOD_LOFT_L2)
    mod_check_loft(Diff3D.LoftGeometry(S; closed=false, cap_start=true, cap_end=true), MOD_LOFT_L3)
    # Clockwise sections: the cap contours are reversed before Earcut
    # (LoftGeometry.js:296-301).
    mod_check_loft(Diff3D.LoftGeometry(mod_sections(32, 5, 7, true); cap_start=true, cap_end=true),
                   MOD_LOFT_L4)
    # A repeated section (zero row distance) and a collapsed last section.
    Dg = mod_sections(33, 4, 6, false)
    Dg[3] = copy(Dg[2])
    Dg[4] = fill(Vec3(0.25, 3.0, -0.5), 6)
    mod_check_loft(Diff3D.LoftGeometry(Dg; cap_start=true), MOD_LOFT_L5)
    # Two identical open sections: zero total u falls back to i / (rows - 1).
    mod_check_loft(Diff3D.LoftGeometry([Dg[2], copy(Dg[2])]; closed=false), MOD_LOFT_L6)
    # Closed seams share one normal (LoftGeometry.js:226-246).
    g = Diff3D.LoftGeometry(S)
    @test all(g.normals[30i + 1:30i + 3] == g.normals[30i + 28:30i + 30] for i in 0:5)

    # Robustness: three.js logs an error for these and returns an empty geometry.
    @test_throws ArgumentError Diff3D.LoftGeometry([S[1]])
    @test_throws ArgumentError Diff3D.LoftGeometry([S[1], S[2][1:5]])
    @test_throws ArgumentError Diff3D.LoftGeometry([Vec3{Float64}[], Vec3{Float64}[]])
    @test_throws ArgumentError Diff3D.LoftGeometry([S[1], [Vec3(NaN, 0.0, 0.0); S[2][2:end]]])
    # The collapsed cap reads past its contour in three.js (TypeError).
    @test_throws ArgumentError Diff3D.LoftGeometry(Dg; cap_end=true)
end

# SelectionBox.js oracle (node/selbox.mjs): the selected names, the zero-based
# instance ids of "inst", the end point as three.js leaves it, and for
# rectangles 0 and 8 the frustum planes (normal..., constant).
const MOD_SELECTION_CASES = [
    (cam=:persp, deep=nothing, k=0,
     objects=String["m8", "m16", "m37"],
     instances=Int[],
     end_point=(-0.2678420916199684, -0.5777970249764621, 0.5),
     planes=((0.08209331853458081, -0.9154162532583605, 0.3940479289660142, -1.313190090162471),
                 (-0.940999809628365, 0.047730428660852725, 0.33502412518986135, -1.388211788036652),
                 (-0.10803541572537433, 0.8481824737254853, -0.5185699954817692, 3.154216298055412),
                 (0.7705782017433934, -0.15700394458378455, -0.617704619039756, 5.72873660158203),
                 (-0.44517615904436636, 0.7522985159329593, -0.4856594798246731, 4.101250275849413),
                 (-Inf, -Inf, NaN, NaN),)),
    (cam=:persp, deep=nothing, k=1,
     objects=String["m3"],
     instances=Int[],
     end_point=(0.8344792793504894, -0.3064046879298985, 0.5)),
    (cam=:persp, deep=nothing, k=2,
     objects=String[],
     instances=Int[],
     end_point=(-0.2821174571290612, -0.804299296811223, 0.5)),
    (cam=:persp, deep=nothing, k=3,
     objects=String["m3", "m3_2", "m13", "m26", "m27", "m34"],
     instances=Int[],
     end_point=(0.8034173501655459, -0.9746920149773359, 0.5)),
    (cam=:persp, deep=nothing, k=4,
     objects=String[],
     instances=Int[],
     end_point=(0.7002907418645918, -0.9405624005012214, 0.5)),
    (cam=:persp, deep=nothing, k=5,
     objects=String["m0", "m1", "m2", "m3", "m3_1", "m4", "m5", "m6", "m7", "m9", "m10", "m11", "m12", "m14", "m15", "m16", "m17", "m18", "m19", "m20", "m22", "m23", "m24", "m25", "m28", "m29", "m30", "m31", "m32", "m35", "m36", "m37", "m38", "m39", "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c8", "c9", "c10", "c11", "c12", "c13", "c14", "c17", "c18", "c19", "c20", "c22", "c23", "c24", "empty"],
     instances=Int[6, 7, 13, 15, 19, 21, 23, 24, 25, 27, 37, 40, 42, 48, 49, 59],
     end_point=(0.7291182167828083, -0.29821586748585105, 0.5)),
    (cam=:persp, deep=nothing, k=6,
     objects=String["m6", "c3", "c11", "c13"],
     instances=Int[],
     end_point=(0.5008659362792969, 0.2983742989599705, 0.5)),
    (cam=:persp, deep=nothing, k=7,
     objects=String["m39"],
     instances=Int[],
     end_point=(0.6427170424722135, -0.5139360260218382, 0.5)),
    (cam=:persp, deep=nothing, k=8,
     objects=String["m0", "m1", "m2", "m3", "m3_0", "m3_1", "m3_2", "m4", "m5", "m6", "m7", "m8", "m9", "m10", "m11", "m12", "m13", "m14", "m15", "m16", "m17", "m18", "m19", "m20", "m21", "m22", "m23", "m24", "m25", "m26", "m27", "m28", "m29", "m30", "m31", "m32", "m33", "m34", "m35", "m36", "m37", "m38", "m39", "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7", "c8", "c9", "c10", "c11", "c12", "c13", "c14", "c15", "c16", "c17", "c18", "c19", "c20", "c22", "c23", "c24", "empty"],
     instances=Int[6, 7, 13, 15, 17, 19, 21, 23, 24, 25, 27, 37, 40, 42, 48, 49, 59],
     end_point=(1.0, -1.0, 0.5),
     planes=((-0.006778778368508577, -0.9994475063046026, -0.03253813616884336, 4.408583994350056),
                 (-0.951930263237668, -0.15819120209401233, -0.26230577102365704, 6.636224850372939),
                 (-0.13263774578276435, 0.7596510847644122, -0.6366611797572697, 4.99924305537788),
                 (0.7679870049888154, -0.15819120209401208, -0.6206218685708398, 5.776266216259679),
                 (-0.5375883986798485, 0.21576640745897577, -0.8151340816191429, 10.374455584186796),
                 (NaN, -Inf, -Inf, NaN),)),
    (cam=:persp, deep=nothing, k=9,
     objects=String[],
     instances=Int[],
     end_point=(0.20000000000000023, -0.4, 0.5)),
    (cam=:persp, deep=nothing, k=10,
     objects=String[],
     instances=Int[],
     end_point=(0.9, -0.5, 0.5)),
    (cam=:persp, deep=14.0, k=0,
     objects=String["m8", "m16", "m37"],
     instances=Int[],
     end_point=(-0.2678420916199684, -0.5777970249764621, 0.5),
     planes=((0.08209331853458081, -0.9154162532583605, 0.3940479289660142, -1.313190090162471),
                 (-0.940999809628365, 0.047730428660852725, 0.33502412518986135, -1.388211788036652),
                 (-0.10803541572537433, 0.8481824737254853, -0.5185699954817692, 3.154216298055412),
                 (0.7705782017433934, -0.15700394458378455, -0.617704619039756, 5.72873660158203),
                 (-0.44517615904436636, 0.7522985159329593, -0.4856594798246731, 4.101250275849413),
                 (-0.4767894886263198, -0.44722004282557554, -0.7567469965784752, 1.4517491043741755),)),
    (cam=:persp, deep=14.0, k=1,
     objects=String[],
     instances=Int[],
     end_point=(0.8344792793504894, -0.3064046879298985, 0.5)),
    (cam=:persp, deep=14.0, k=2,
     objects=String[],
     instances=Int[],
     end_point=(-0.2821174571290612, -0.804299296811223, 0.5)),
    (cam=:persp, deep=14.0, k=3,
     objects=String["m3", "m3_2", "m13", "m26", "m27", "m34"],
     instances=Int[],
     end_point=(0.8034173501655459, -0.9746920149773359, 0.5)),
    (cam=:persp, deep=14.0, k=4,
     objects=String[],
     instances=Int[],
     end_point=(0.7002907418645918, -0.9405624005012214, 0.5)),
    (cam=:persp, deep=14.0, k=5,
     objects=String["m1", "m2", "m4", "m5", "m6", "m7", "m10", "m11", "m12", "m14", "m15", "m18", "m19", "m20", "m22", "m23", "m25", "m28", "m30", "m31", "m32", "m35", "m36", "m37", "m38", "m39", "c0", "c2", "c5", "c8", "c11", "c12", "c13", "c14", "c18", "c19", "c20", "c24", "empty"],
     instances=Int[6, 13, 15, 19, 21, 23, 24, 25, 27, 40, 48, 49, 59],
     end_point=(0.7291182167828083, -0.29821586748585105, 0.5)),
    (cam=:persp, deep=14.0, k=6,
     objects=String["m6", "c3", "c11", "c13"],
     instances=Int[],
     end_point=(0.5008659362792969, 0.2983742989599705, 0.5)),
    (cam=:persp, deep=14.0, k=7,
     objects=String["m39"],
     instances=Int[],
     end_point=(0.6427170424722135, -0.5139360260218382, 0.5)),
    (cam=:persp, deep=14.0, k=8,
     objects=String["m1", "m2", "m4", "m5", "m6", "m7", "m10", "m11", "m12", "m15", "m18", "m19", "m23", "m25", "m28", "m31", "m32", "m33", "m35", "m37", "c0", "c2", "c5", "c11", "c12", "c13", "c14", "c16", "c19", "c24", "empty"],
     instances=Int[13, 15, 17, 21, 23, 24, 25, 27, 40, 49],
     end_point=(1.0, -1.0, 0.5),
     planes=((-0.006778778368508577, -0.9994475063046026, -0.03253813616884336, 4.408583994350056),
                 (-0.951930263237668, -0.15819120209401233, -0.26230577102365704, 6.636224850372939),
                 (-0.13263774578276435, 0.7596510847644122, -0.6366611797572697, 4.99924305537788),
                 (0.7679870049888154, -0.15819120209401208, -0.6206218685708398, 5.776266216259679),
                 (-0.5375883986798485, 0.21576640745897577, -0.8151340816191429, 10.374455584186796),
                 (-0.19245579220820005, -0.33102396259810485, -0.9237878025993645, -1.3483662532761398),)),
    (cam=:persp, deep=14.0, k=9,
     objects=String[],
     instances=Int[],
     end_point=(0.20000000000000023, -0.4, 0.5)),
    (cam=:persp, deep=14.0, k=10,
     objects=String[],
     instances=Int[],
     end_point=(0.9, -0.5, 0.5)),
    (cam=:ortho, deep=nothing, k=0,
     objects=String["m12", "m16"],
     instances=Int[],
     end_point=(-0.2678420916199684, -0.19820059090852737, 0.5),
     planes=((-0.08633531446374684, -0.8978872704229618, 0.4316765723187314, -0.81082059917125),
                 (-0.98058067569092, 1.0315736209839726e-16, -0.19611613513818404, -1.4609568633816454),
                 (0.08633531446374684, 0.8978872704229618, -0.4316765723187314, 2.3637151021764424),
                 (0.98058067569092, -1.1461929122044141e-16, 0.19611613513818404, 5.401667631654577),
                 (0.1760901812651247, -0.4402254531628116, -0.880450906325624, 11.25781669160055),
                 (0.17609018126512588, -0.4402254531628118, -0.8804509063256237, 38.64218330839945),)),
    (cam=:ortho, deep=nothing, k=1,
     objects=String["m3", "m3_1"],
     instances=Int[],
     end_point=(0.1336046541109681, -0.3064046879298985, 0.5)),
    (cam=:ortho, deep=nothing, k=2,
     objects=String["m8", "m16"],
     instances=Int[],
     end_point=(-0.3873118325136602, -0.3545987429097295, 0.5)),
    (cam=:ortho, deep=nothing, k=3,
     objects=String["m3", "m3_1", "m13", "m26", "m27", "m34", "c7"],
     instances=Int[],
     end_point=(0.8034173501655459, -0.0867236191406846, 0.5)),
    (cam=:ortho, deep=nothing, k=4,
     objects=String["m21"],
     instances=Int[],
     end_point=(-0.6952593601308763, -0.9405624005012214, 0.5)),
    (cam=:ortho, deep=nothing, k=5,
     objects=String["m0", "m1", "m3", "m3_1", "m5", "m6", "m7", "m9", "m10", "m11", "m14", "m17", "m18", "m20", "m22", "m23", "m24", "m29", "m35", "m36", "m38", "c0", "c1", "c2", "c3", "c4", "c6", "c8", "c9", "c10", "c13", "c14", "c17", "c18", "c20", "c22", "c23", "empty"],
     instances=Int[7, 23, 37, 42, 48],
     end_point=(0.7291182167828083, 0.9634893308393657, 0.5)),
    (cam=:ortho, deep=nothing, k=6,
     objects=String["c1"],
     instances=Int[],
     end_point=(0.5008659362792969, 0.6217202907428145, 0.5)),
    (cam=:ortho, deep=nothing, k=7,
     objects=String["m3", "m27"],
     instances=Int[],
     end_point=(0.6427170424722135, -0.5139360260218382, 0.5)),
    (cam=:ortho, deep=nothing, k=8,
     objects=String["m0", "m1", "m2", "m3", "m3_0", "m3_1", "m3_2", "m5", "m6", "m7", "m8", "m9", "m10", "m11", "m12", "m13", "m14", "m16", "m17", "m18", "m20", "m21", "m22", "m23", "m24", "m26", "m27", "m28", "m29", "m30", "m31", "m32", "m33", "m34", "m35", "m36", "m37", "m38", "m39", "c0", "c1", "c2", "c3", "c4", "c6", "c7", "c8", "c9", "c10", "c12", "c13", "c14", "c15", "c17", "c18", "c20", "c22", "c23", "c24", "empty"],
     instances=Int[7, 13, 19, 23, 37, 42, 48],
     end_point=(1.0, -1.0, 0.5),
     planes=((-0.08633531446374641, -0.8978872704229617, 0.43167657231873163, 4.09090909090909),
                 (-0.9805806756909202, 6.091270391174318e-17, -0.19611613513818413, 5.454545454545456),
                 (0.0863353144637464, 0.8978872704229618, -0.4316765723187316, 4.090909090909092),
                 (0.9805806756909202, -7.831633360081265e-17, 0.1961161351381841, 5.454545454545457),
                 (0.17609018126512468, -0.4402254531628119, -0.8804509063256238, 11.25781669160055),
                 (0.17609018126512493, -0.4402254531628121, -0.8804509063256238, 38.64218330839945),)),
    (cam=:ortho, deep=nothing, k=9,
     objects=String[],
     instances=Int[],
     end_point=(0.20000000000000023, -0.4, 0.5)),
    (cam=:ortho, deep=nothing, k=10,
     objects=String[],
     instances=Int[],
     end_point=(-0.7, -0.4999999999999998, 0.5))
]

# The scene of node/selbox.mjs, drawing the same xorshift values in the same order.
function mod_selection_scene()
    r = ModXorshift(4242)
    f(lo, hi) = Float64(Float32(lo + (hi - lo) * r()))
    function geometry(n)
        p = [f(-0.6, 0.6) for _ in 1:3n]
        return BufferGeometry(p, Float64[], Float64[], Int[], n, 0)
    end
    function place!(o)
        o.position = Vec3(f(-5, 5), f(-4, 4), f(-6, 3))
        o.rotation = Euler(f(-3, 3), f(-3, 3), f(-3, 3))
        s = f(0.5, 1.8)
        o.scale = Vec3(s, f(0.5, 1.8), s)
        return o
    end
    mat = MeshBasicMaterial()
    scene = Scene()
    meshes = Dict{String, Any}()
    for i in 0:39
        o = place!(Mesh(geometry(5), mat; name="m$i"))
        add!(scene, o)
        meshes[o.name] = o
    end
    group = place!(Group(; name="g"))
    add!(scene, group)
    kinds = (Mesh, LineObject, LineSegments, LineLoop, PointsObject)
    for i in 0:24
        o = place!(kinds[i % 5 + 1](geometry(4), mat; name="c$i"))
        add!(group, o)
    end
    for i in 0:2
        add!(meshes["m3"], place!(Mesh(geometry(3), mat; name="m3_$i")))
    end
    add!(scene, place!(Sprite(SpriteMaterial(); name="sprite")))
    add!(scene, place!(Mesh(BufferGeometry(), mat; name="empty")))
    inst = InstancedMesh(geometry(3), mat, 60; name="inst")
    place!(inst)
    add!(group, inst)
    for i in 1:60
        sx, sy, sz = f(0.2, 2), f(0.2, 2), f(0.2, 2)
        tx, ty, tz = f(-4, 4), f(-4, 4), f(-4, 4)
        inst.instance_matrices[i] = Mat4{Float64}((sx, 0.0, 0.0, 0.0, 0.0, sy, 0.0, 0.0,
                                                   0.0, 0.0, sz, 0.0, tx, ty, tz, 1.0))
    end
    persp = PerspectiveCamera(; fov=deg2rad(50), aspect=1.4, near=0.1, far=100.0, zoom=1.2)
    persp.position = Vec3(3.0, 4.0, 12.0)
    persp.target = Vec3(0.5, -0.3, 0.0)
    ortho = OrthographicCamera(; left=-6.0, right=6.0, top=4.5, bottom=-4.5, near=0.1, far=50.0,
                               zoom=1.1)
    ortho.position = Vec3(-2.0, 5.0, 10.0)
    ortho.target = Vec3(0.0, 0.0, 0.0)
    q = ModXorshift(77)
    rects = [(-1 + 2 * q(), -1 + 2 * q(), -1 + 2 * q(), -1 + 2 * q()) for _ in 1:8]
    push!(rects, (-1.0, 1.0, 1.0, -1.0), (0.2, 0.3, 0.2, -0.4), (0.9, -0.5, -0.7, -0.5))
    return (; scene, inst, persp, ortho, rects)
end

@testset "SelectionBox matches SelectionBox.js" begin
    world = mod_selection_scene()
    boxes = Dict((:persp, nothing) => Diff3D.SelectionBox(world.persp, world.scene),
                 (:persp, 14.0) => Diff3D.SelectionBox(world.persp, world.scene; deep=14),
                 (:ortho, nothing) => Diff3D.SelectionBox(world.ortho, world.scene))
    for case in MOD_SELECTION_CASES
        box = boxes[(case.cam, case.deep)]
        x0, y0, x1, y1 = world.rects[case.k + 1]
        sel = Diff3D.selection_box_select(box, Vec3(x0, y0, 0.5), Vec3(x1, y1, 0.5))
        # Depth-first visiting order (SelectionBox.js:228-298); sprites are skipped.
        @test [o.name for o in sel.objects] == case.objects
        @test sel.objects === box.collection && sel.instances === box.instances
        # Zero-based ids in three.js (SelectionBox.js:236-252).
        @test sel.instances[world.inst] == case.instances .+ 1
        # _updateFrustum widens a zero-size rectangle and sorts the perspective
        # corners in place (SelectionBox.js:123-146).
        @test (box.end_point.x, box.end_point.y, box.end_point.z) == case.end_point
        if hasproperty(case, :planes)
            for (plane, expected) in zip(box.frustum.planes, case.planes)
                got = (plane.normal.x, plane.normal.y, plane.normal.z, plane.constant)
                # The default deep (Number.MAX_VALUE) overflows the far plane
                # to Inf and NaN coefficients, so it rejects no point.
                @test all(isfinite(e) ? abs(g - e) <= 1e-12 * max(1, abs(e)) : isequal(g, e)
                          for (g, e) in zip(got, expected))
            end
        end
    end
    # A whole-screen orthographic selection: z is ignored and the planes are unit.
    box = boxes[(:ortho, nothing)]
    Diff3D.selection_box_select(box, Vec3(-1.0, 1.0, 0.0), Vec3(1.0, -1.0, 0.0))
    @test all(abs(p.normal.x^2 + p.normal.y^2 + p.normal.z^2 - 1) < 1e-12 for p in box.frustum.planes)
    # Default points reuse the last selection (SelectionBox.js:104-105).
    again = Diff3D.selection_box_select(box)
    @test length(again.objects) == 60

    @test_throws ArgumentError Diff3D.SelectionBox(world.persp, world.scene; deep=0)
    @test_throws ArgumentError Diff3D.SelectionBox(world.persp, world.scene; deep=NaN)
    @test_throws ArgumentError Diff3D.selection_box_select(box, Vec3(NaN, 0.0, 0.5), Vec3(1.0, 1.0, 0.5))
    @test_throws ArgumentError Diff3D.selection_box_select(box, Vec3(0.0, 0.0, 0.5), Vec3(Inf, 1.0, 0.5))
end
