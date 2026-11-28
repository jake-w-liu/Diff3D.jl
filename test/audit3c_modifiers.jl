using Test, Diff3D, SHA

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
