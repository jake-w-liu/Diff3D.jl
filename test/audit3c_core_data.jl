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

@testset "BufferGeometry name, uuid, user_data (BufferGeometry.js)" begin
    g = BoxGeometry(width=2.0, height=3.0)
    @test g.name == ""                        # BufferGeometry.js:88
    @test (@atomic g.uuid) === nothing        # generated on first use
    id = Diff3D.geometry_uuid(g)
    @test occursin(r"^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$", id)
    @test Diff3D.geometry_uuid(g) === id      # stable once read
    # Concurrent first reads agree on one value.
    h = BufferGeometry()
    ids = fetch.([Threads.@spawn Diff3D.geometry_uuid(h) for _ in 1:16])
    @test all(==(ids[1]), ids)
    g.name = "box"
    Diff3D.geometry_user_data(g)["tag"] = 1
    # BoxGeometry.clone(): name copied, userData shared by reference
    # (BufferGeometry.js:1456), a new uuid, parameters copied
    # (BoxGeometry.js:194-200). Node: clone_userdata_shared = true.
    c = clone(g)
    @test c.name == "box"
    @test Diff3D.geometry_user_data(c) === Diff3D.geometry_user_data(g)
    @test Diff3D.geometry_uuid(c) != id
    # copy! keeps the destination's uuid (three.js copy does not touch uuid).
    d = BufferGeometry()
    did = Diff3D.geometry_uuid(d)
    copy!(d, g)
    @test Diff3D.geometry_uuid(d) == did && d.name == "box"
    @test Diff3D.geometry_user_data(d)["tag"] == 1
    # toNonIndexed returns a new geometry with the default name and no
    # parameters (Node: nonindexed_name = "", parameters undefined).
    n = to_non_indexed(g)
    @test n.name == "" && Diff3D.geometry_parameters(n) === nothing
    @test isempty(Diff3D.geometry_user_data(BufferGeometry()))
end

@testset "Generator parameters (each geometry's constructor and copy())" begin
    g = BoxGeometry(width=2.0, height=3.0)
    # Node: new BoxGeometry(2, 3).parameters
    @test Diff3D.geometry_parameters(g) == (width=2.0, height=3.0, depth=1.0,
                                            width_segments=1, height_segments=1,
                                            depth_segments=1)
    @test Diff3D.geometry_parameters(clone(g)) == Diff3D.geometry_parameters(g)
    # In-place operations keep them (three.js applyMatrix4 leaves parameters).
    scale_geometry!(g, 2.0, 2.0, 2.0)
    @test Diff3D.geometry_parameters(g).width == 2.0
    rebuilt = BoxGeometry(; Diff3D.geometry_parameters(g)...)
    @test rebuilt.positions == BoxGeometry(width=2.0, height=3.0).positions
    # Node: new SphereGeometry().parameters (defaults filled in). Values are
    # kept as passed, so the default theta_length is the constant π.
    @test Diff3D.geometry_parameters(SphereGeometry()) ==
          (radius=1.0, width_segments=32, height_segments=16, phi_start=0.0,
           phi_length=6.283185307179586, theta_start=0.0, theta_length=π)
    # ConeGeometry overrides CylinderGeometry's parameters (ConeGeometry.js).
    @test Diff3D.geometry_parameters(ConeGeometry(radius=2.0)) ==
          (radius=2.0, height=1.0, radial_segments=32, height_segments=1,
           open_ended=false, theta_start=0.0, theta_length=6.283185307179586)
    # The polyhedra keep only radius and detail (IcosahedronGeometry.js).
    @test Diff3D.geometry_parameters(IcosahedronGeometry(radius=2.0, detail=1)) == (radius=2.0, detail=1)
    for G in (OctahedronGeometry, TetrahedronGeometry, DodecahedronGeometry)
        @test Diff3D.geometry_parameters(G(radius=0.5)) == (radius=0.5, detail=0)
    end
    for (G, names) in ((PlaneGeometry, (:width, :height, :width_segments, :height_segments)),
                      (CylinderGeometry, (:radius_top, :radius_bottom, :height, :radial_segments,
                                          :height_segments, :open_ended, :theta_start, :theta_length)),
                      (TorusGeometry, (:radius, :tube, :radial_segments, :tubular_segments, :arc,
                                       :theta_start, :theta_length)),
                      (TorusKnotGeometry, (:radius, :tube, :tubular_segments, :radial_segments,
                                           :p_val, :q_val)),
                      (RingGeometry, (:inner_radius, :outer_radius, :theta_segments, :phi_segments,
                                      :theta_start, :theta_length)),
                      (CircleGeometry, (:radius, :segments, :theta_start, :theta_length)),
                      (CapsuleGeometry, (:radius, :length, :cap_segments, :radial_segments,
                                         :height_segments)),
                      (RoundedBoxGeometry, (:width, :height, :depth, :segments, :radius)))
        @test keys(Diff3D.geometry_parameters(G())) == names
    end
    @test Diff3D.geometry_parameters(RoundedBoxGeometry(segments=0)).segments == 0
    pts = [Vec2(0.5, -0.5), Vec2(1.0, 0.0), Vec2(0.5, 0.5)]
    @test Diff3D.geometry_parameters(LatheGeometry(pts; segments=6)) ==
          (points=pts, segments=6, phi_start=0.0, phi_length=2π)
    path = [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 0.0, 0.0), Vec3(1.0, 1.0, 0.0)]
    @test Diff3D.geometry_parameters(TubeGeometry(path; radius=0.1)).path === path
    curve = LineCurve3(Vec3(0.0, 0.0, 0.0), Vec3(0.0, 0.0, 1.0))
    @test keys(Diff3D.geometry_parameters(TubeGeometry(curve))) ==
          (:path, :tubular_segments, :radius, :radial_segments, :closed)
    shape = Shape()
    move_to!(shape, 0.0, 0.0); line_to!(shape, 1.0, 0.0); line_to!(shape, 0.0, 1.0)
    @test Diff3D.geometry_parameters(ShapeGeometry(shape)) ==
          (shape=shape, curve_segments=12, triangulation=:ear_clip)
    @test Diff3D.geometry_parameters(ExtrudeGeometry(shape; depth=2.0)) ==
          (shape=shape, curve_segments=12, depth=2.0)
    tri = [Vec2(0.0, 0.0), Vec2(1.0, 0.0), Vec2(0.0, 1.0)]
    @test Diff3D.geometry_parameters(ExtrudeGeometry(tri; triangulation=:earcut)).triangulation == :earcut
    @test Diff3D.geometry_parameters(ShapeGeometry(tri)).shape === tri
    box = BoxGeometry()
    @test Diff3D.geometry_parameters(wireframe_geometry(box)).geometry === box
    @test Diff3D.geometry_parameters(edges_geometry(box; threshold_angle=0.2)) ==
          (geometry=box, threshold_angle=0.2)
    f = (u, v) -> Vec3(u, v, 0.0)
    @test Diff3D.geometry_parameters(ParametricGeometry(f, 3, 4)) == (func=f, slices=3, stacks=4)
    # Hand-built and derived geometries have none.
    @test Diff3D.geometry_parameters(BufferGeometry()) === nothing
    @test Diff3D.geometry_parameters(merge_geometries([BoxGeometry(), BoxGeometry()])) === nothing
    # The pre-existing positional constructors keep working.
    @test BufferGeometry(Float64[], Float64[], Float64[], Int[], 0, 0,
                         Dict{Symbol,BufferAttribute}(), NTuple{3,Int}[], (1, 2)).draw_range == (1, 2)
end

@testset "Morph target dictionary and updateMorphTargets (Mesh.js:137-163)" begin
    # Node: three morph position targets named "smile", "", "smile":
    # influences [0,0,0], dictionary {"1": 1, "smile": 2} (0-based values).
    g = BufferGeometry([0.0, 0.0, 0.0], Float64[], Float64[], Int[], 1, 0)
    for i in 0:2
        set_attribute!(g, Symbol(:morphPosition, i), [1.0, 0.0, 0.0], 3)
    end
    m = Mesh(g, MeshBasicMaterial(); morph_target_influences=[0.5],
             morph_target_names=["smile", "", "smile"])
    old_influences = m.morph_target_influences
    @test Diff3D.update_morph_targets!(m) === m
    @test m.morph_target_influences == [0.0, 0.0, 0.0]
    @test m.morph_target_influences !== old_influences    # new arrays, as three.js
    @test Diff3D.morph_target_dictionary(m) == Dict("1" => 2, "smile" => 3)
    # A geometry without morph attributes leaves the object unchanged
    # (Node: influences stay [0.25]).
    m2 = Mesh(BoxGeometry(), MeshBasicMaterial(); morph_target_influences=[0.25])
    Diff3D.update_morph_targets!(m2)
    @test m2.morph_target_influences == [0.25]
    @test Diff3D.morph_target_dictionary(m2) == Dict("0" => 1)
    # Normal-only targets on Points: Node dictionary {"0": 0, "1": 1}.
    gp = BufferGeometry([0.0, 0.0, 0.0], Float64[], Float64[], Int[], 1, 0)
    set_attribute!(gp, :morphNormal0, [1.0, 0.0, 0.0], 3)
    set_attribute!(gp, :morphNormal1, [1.0, 0.0, 0.0], 3)
    p = PointsObject(gp, PointsMaterial())
    Diff3D.update_morph_targets!(p)
    @test p.morph_target_influences == [0.0, 0.0]
    @test p.morph_target_names == ["0", "1"]
    @test Diff3D.morph_target_dictionary(p) == Dict("0" => 1, "1" => 2)
    # Line objects too; a sparse target list counts up to the largest index.
    gl = BufferGeometry([0.0, 0.0, 0.0, 1.0, 0.0, 0.0], Float64[], Float64[], Int[], 2, 0)
    set_attribute!(gl, :morphPosition3, zeros(6), 3)
    l = LineObject(gl, LineBasicMaterial(); morph_target_names=["a"])
    Diff3D.update_morph_targets!(l)
    @test l.morph_target_influences == zeros(4)
    @test l.morph_target_names == ["a", "1", "2", "3"]
    @test_throws ArgumentError Diff3D.update_morph_targets!(Group())
    @test_throws ArgumentError Diff3D.morph_target_dictionary(Group())
end

