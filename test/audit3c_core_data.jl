using Test, Diff3D

# Oracle values below come from three.js r186 (build/three.module.js) run
# under Node v26; each block names the three.js source it exercises.

@testset "BufferAttribute normalized accessors (BufferAttribute.js, MathUtils.js)" begin
    # Uint8BufferAttribute([0,128,255,51], 2, true): getX..getComponent
    # decode with MathUtils.denormalize (value / 255).
    u8 = Diff3D.Uint8BufferAttribute([0, 128, 255, 51], 2, true)
    @test u8 isa BufferAttribute{UInt8}
    @test u8.normalized
    @test Diff3D.attribute_count(u8) == 2
    @test Diff3D.attribute_get_x(u8, 1) == 0.0
    @test Diff3D.attribute_get_y(u8, 1) == 0.5019607843137255
    @test Diff3D.attribute_get_x(u8, 2) == 1.0
    @test Diff3D.attribute_get_y(u8, 2) == 0.2
    @test Diff3D.attribute_get_component(u8, 2, 2) == 0.2
    # setX(0,.5), setY(0,1.5), setXY(1,-.25,.2): Math.round(v*255) then the
    # Uint8Array store wraps modulo 256 (383 -> 127, -64 -> 192).
    Diff3D.attribute_set_x!(u8, 1, 0.5)
    Diff3D.attribute_set_y!(u8, 1, 1.5)
    Diff3D.attribute_set_xy!(u8, 2, -0.25, 0.2)
    @test u8.data == UInt8[128, 127, 192, 51]

    # Int8 normalized: denormalize clamps at -1 (MathUtils.js denormalize).
    i8 = Diff3D.Int8BufferAttribute([-128, -127, 0, 127], 1, true)
    @test [Diff3D.attribute_get_x(i8, i) for i in 1:4] == [-1.0, -1.0, 0.0, 1.0]
    Diff3D.attribute_set_x!(i8, 1, -0.5)   # Math.round(-63.5) = -63
    Diff3D.attribute_set_x!(i8, 2, 2.0)    # 254 -> ToInt8 -> -2
    @test i8.data == Int8[-63, -2, 0, 127]

    # Int16 normalized through applyNormalMatrix (decode, transform,
    # normalize, re-encode with Math.round(v * 32767)).
    n16 = Diff3D.Int16BufferAttribute([32767, 0, 0, 0, 16384, 16384, 0, 0, 0], 3, true)
    nm = Mat3((0.38242109364224425, 0.3221088436188455, 0.0, -0.644217687237691,
               0.7648421872844885, 0.0, 0.0, 0.0, 1.0))
    Diff3D.attribute_apply_normal_matrix!(n16, nm)
    @test n16.data == Int16[25062, 21109, 0, -14926, 17721, 23170, 0, 0, 0]

    # The element types three.js normalizes are the only ones accepted.
    @test_throws ArgumentError BufferAttribute([1.0, 2.0], 1, true)
    @test_throws ArgumentError Diff3D.Float16BufferAttribute([0.5], 1, true)
    @test BufferAttribute(Float32[0.25], 1, true).normalized
    @test Diff3D.attribute_get_x(BufferAttribute(Float32[0.25], 1, true), 1) == 0.25
end

@testset "BufferAttribute typed stores (typed-array conversion)" begin
    # new Uint8Array([300.7, -1, NaN, 255.9]) and setX on it.
    raw = Diff3D.Uint8BufferAttribute([300.7, -1, NaN, 255.9], 1)
    @test raw.data == UInt8[44, 255, 0, 255]
    @test !raw.normalized
    Diff3D.attribute_set_x!(raw, 1, 300.7)
    Diff3D.attribute_set_x!(raw, 2, -129.5)
    Diff3D.attribute_set_x!(raw, 3, Inf)
    @test raw.data == UInt8[44, 127, 0, 255]
    @test Diff3D.attribute_get_x(raw, 1) === 0x2c   # not normalized: raw element
    i8 = Diff3D.Int8BufferAttribute(3, 1)
    @test i8.data == Int8[0, 0, 0]
    Diff3D.attribute_set_x!(i8, 1, -129.5)
    Diff3D.attribute_set_x!(i8, 2, 128.2)
    Diff3D.attribute_set_x!(i8, 3, -0.9)
    @test i8.data == Int8[127, -128, 0]
    i32 = Diff3D.Int32BufferAttribute([0, 0], 1)
    Diff3D.attribute_set_x!(i32, 1, 3e9)
    Diff3D.attribute_set_x!(i32, 2, -2147483649)
    @test i32.data == Int32[-1294967296, 2147483647]
    u32 = Diff3D.Uint32BufferAttribute([0, 0], 1)
    Diff3D.attribute_set_x!(u32, 1, -1)
    Diff3D.attribute_set_x!(u32, 2, 4294967296 + 5.5)
    @test u32.data == UInt32[4294967295, 5]
    # Uint8ClampedArray: clamp, round half to even, NaN -> 0.
    cl = Diff3D.Uint8ClampedBufferAttribute([-5, 2.5, 3.5, 300, NaN, 0.5, 1.5], 1)
    @test cl.data == UInt8[0, 2, 4, 255, 0, 0, 2]
    f32 = Diff3D.Float32BufferAttribute([0.1, 1e39, -2.5], 1)
    @test f32 isa BufferAttribute{Float32}
    @test Float64(Diff3D.attribute_get_x(f32, 1)) == 0.10000000149011612
    @test Diff3D.attribute_get_x(f32, 2) == Inf32
    # Float16BufferAttribute.setX stores DataUtils.toHalfFloat (truncating).
    f16 = Diff3D.Float16BufferAttribute(3, 1)
    Diff3D.attribute_set_x!(f16, 1, 1.00146484375)
    Diff3D.attribute_set_x!(f16, 2, 70000)
    Diff3D.attribute_set_x!(f16, 3, -0.1)
    @test Float64.(f16.data) == [1.0009765625, 65504.0, -0.0999755859375]
    @test Diff3D.Uint16BufferAttribute([1, 2], 2).data isa Vector{UInt16}
    @test Diff3D.Int16BufferAttribute([1, 2], 2).data isa Vector{Int16}
end

@testset "BufferAttribute matrices, copyAt, copyArray, clone" begin
    m3 = Mat3((1.0, 4.0, 7.0, 2.0, 5.0, 8.0, 3.0, 6.0, 10.0))  # Matrix3.set(1,2,3,4,5,6,7,8,10)
    a2 = Diff3D.Float32BufferAttribute([1, 2, -3, 0.5], 2)
    Diff3D.attribute_apply_matrix3!(a2, m3)
    @test a2.data == Float32[8, 20, 1, -3.5]
    a3 = Diff3D.Float32BufferAttribute([1, 2, 3, -1, 0.5, 2], 3)
    Diff3D.attribute_apply_matrix3!(a3, m3)
    @test a3.data == Float32[14, 32, 53, 6, 10.5, 17]
    a1 = BufferAttribute([1.0, 2.0], 1)
    Diff3D.attribute_apply_matrix3!(a1, m3)   # other item sizes: unchanged
    @test a1.data == [1.0, 2.0]
    m4 = Mat4((1.0, 0.0, 0.1, 0.05, 0.5, 1.0, 0.0, 0.1, 0.0, 0.25, 1.0, 0.0, 2.0, -1.0, 3.0, 1.0))
    a4 = Diff3D.Float32BufferAttribute([1, 2, 3, 9, -1, 0.5, 2, 8], 4)
    Diff3D.attribute_apply_matrix4!(a4, m4)
    @test Float64.(a4.data) == [3.200000047683716, 1.399999976158142, 4.880000114440918, 9,
                                1.25, 0, 4.900000095367432, 8]
    @test_throws ArgumentError Diff3D.attribute_apply_matrix4!(BufferAttribute([1.0, 2.0], 2), m4)
    dm = Mat4((1.0, 0.0, 0.0, 0.0, 0.0, 0.955336489125606, 0.29552020666133955, 0.0,
               0.0, -0.29552020666133955, 0.955336489125606, 0.0, 5.0, 6.0, 7.0, 1.0))
    d3 = Diff3D.Float32BufferAttribute([1, 0, 0, 0, 3, 4], 3)
    Diff3D.attribute_transform_direction!(d3, dm)
    @test Float64.(d3.data) == [1, 0, 0, 0, 0.3367857336997986, 0.9415813088417053]

    # copyAt / copyArray copy raw elements with the destination's conversion.
    dst = Diff3D.Uint8BufferAttribute([0, 0, 0, 0], 2, true)
    src = Diff3D.Float32BufferAttribute([1.5, 2.7, 300.2, -4.2, 9], 1)
    Diff3D.attribute_copy_at!(dst, 2, src, 3)
    @test dst.data == UInt8[0, 0, 44, 252]
    Diff3D.attribute_copy_array!(dst, [7.9, 256])
    @test dst.data == UInt8[7, 0, 44, 252]
    @test_throws ArgumentError Diff3D.attribute_copy_array!(dst, zeros(5))
    @test_throws ArgumentError Diff3D.attribute_copy_at!(dst, 1, src, 5)  # one element left
    @test_throws ArgumentError Diff3D.attribute_get_x(dst, 3)
    @test_throws ArgumentError Diff3D.attribute_get_component(dst, 1, 3)

    c = Diff3D.clone(dst)
    @test c.normalized && c.item_size == 2 && c.data == dst.data && c.data !== dst.data
    @test c isa BufferAttribute{UInt8}
    d = Diff3D.Uint8BufferAttribute(0, 2, true)
    @test copy!(d, dst) === d && d.data == dst.data && d.data !== dst.data
    @test_throws ArgumentError copy!(Diff3D.Uint8BufferAttribute(0, 2), dst)
    @test_throws ArgumentError copy!(Diff3D.Int8BufferAttribute(0, 2, true), dst)
end

@testset "BufferAttribute compatibility and geometry storage" begin
    # The two-argument constructor keeps its meaning (normalized = false).
    a = BufferAttribute([1.0, 2.0, 3.0], 3)
    @test !a.normalized && a.item_size == 3
    @test BufferAttribute{Float64}([1, 2], 1).data == [1.0, 2.0]
    # A normalized attribute is decoded on set_attribute!, so every renderer
    # and exporter reads the values three.js getX returns.
    g = BoxGeometry()
    colors = Diff3D.Uint8BufferAttribute(fill(0x80, 3 * g.n_vertices), 3, true)
    set_attribute!(g, :color, colors)
    stored = get_attribute(g, :color)
    @test stored isa BufferAttribute{Float64} && !stored.normalized
    @test all(==(128 / 255), stored.data)
    plain = Diff3D.Uint16BufferAttribute(collect(1:g.n_vertices), 1)
    set_attribute!(g, :skinIndexLike, plain)
    @test get_attribute(g, :skinIndexLike) === plain   # shared, as three.js setAttribute
    @test_throws ArgumentError set_attribute!(g, :bad, BufferAttribute([1.0, 2.0], 3))
    # mergeAttributes keeps the flag and refuses mixed flags.
    m = merge_attributes([Diff3D.Uint8BufferAttribute([1, 2], 1, true),
                          Diff3D.Uint8BufferAttribute([3], 1, true)])
    @test m.normalized && m.data == UInt8[1, 2, 3]
    @test_throws ArgumentError merge_attributes([Diff3D.Uint8BufferAttribute([1], 1, true),
                                                 Diff3D.Uint8BufferAttribute([3], 1)])
    @test_throws ArgumentError interleave_attributes([Diff3D.Uint8BufferAttribute([1], 1, true)])
end

