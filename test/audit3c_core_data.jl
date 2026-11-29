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

# A two-bone skin under a translated Group, bound in place and then posed
# (the same scene in three.js r186 gives the oracle numbers below).
function _core_skin_scene()
    b0 = Bone(name="root")
    b0.position = Vec3(1.0, 0.0, 0.0)
    b0.rotation = Euler(0.0, 0.0, 0.3)
    b1 = Bone(name="tip")
    b1.position = Vec3(0.0, 2.0, 0.0)
    b1.scale = Vec3(2.0, 2.0, 2.0)
    add!(b0, b1)
    group = Group()
    group.position = Vec3(0.0, 0.0, 5.0)
    add!(group, b0)
    skeleton = Skeleton([b0, b1])
    geo = BufferGeometry([0.0, 1.0, 0.0, 0.0, 3.0, 0.0, 1.0, 1.0, 1.0],
                         Float64[], Float64[], Int[], 3, 0)
    mesh = SkinnedMesh(geo, MeshBasicMaterial(), skeleton,
                       [(1, 2, 1, 1), (2, 1, 1, 1), (1, 1, 1, 1)],
                       [(0.25, 0.75, 0.0, 0.0), (1.0, 0.0, 0.0, 0.0), (1.0, 0.0, 0.0, 0.0)])
    mesh.position = Vec3(0.5, 0.0, 0.0)
    add!(group, mesh)
    bind_skeleton!(mesh, skeleton)
    b0.rotation = Euler(0.2, 0.0, 0.9)
    b1.position = Vec3(0.5, 1.5, 0.0)
    b1.rotation = Euler(0.0, 0.4, 0.0)
    return mesh, skeleton, b0, b1
end

@testset "SkinnedMesh members (SkinnedMesh.js, Skeleton.js)" begin
    mesh, skeleton, b0, b1 = _core_skin_scene()
    # applyBoneTransform(0, Vector3(0,1,0)) and (0, Vector4(0,1,0,0)).
    v3 = Diff3D.apply_bone_transform(mesh, 1, Vec3(0.0, 1.0, 0.0))
    @test [v3.x, v3.y, v3.z] ≈ [0.05624445221238317, 0.5893352437357522, 0.1737450113774628] atol=1e-12
    v4 = Diff3D.apply_bone_transform(mesh, 1, Vec4(0.0, 1.0, 0.0, 0.0))
    @test [v4.x, v4.y, v4.z, v4.w] ≈ [-0.5755181946712187, 0.8125992095732928, 0.07665581208618157, 0.0] atol=1e-12
    @test_throws ArgumentError Diff3D.apply_bone_transform(mesh, 4, Vec3(0.0, 0.0, 0.0))
    # computeBoundingBox / computeBoundingSphere of the posed vertices.
    box = compute_bounding_box(mesh)
    @test [box.min.x, box.min.y, box.min.z] ≈ [-0.924190840293424, 0.5893352437357522, 0.1737450113774628] atol=1e-12
    @test [box.max.x, box.max.y, box.max.z] ≈ [0.34802533405980374, 2.236058901602106, 1.2001240233006083] atol=1e-12
    sphere = compute_bounding_sphere(mesh)
    @test [sphere.center.x, sphere.center.y, sphere.center.z] ≈
          [-0.32085905841174167, 1.336643014088832, 0.372271022849888] atol=1e-12
    @test sphere.radius ≈ 1.1554256304710586 atol=1e-12
    # pose(): b0's parent is a Group, so its local matrix is its bind world
    # matrix: position (1,0,5), quaternion (0,0,0.14943813247359922,0.98877...).
    @test Diff3D.skinned_mesh_pose!(mesh) === mesh
    @test [b0.position.x, b0.position.y, b0.position.z] ≈ [1.0, 0.0, 5.0] atol=1e-12
    q = quat_from_euler(b0.rotation.x, b0.rotation.y, b0.rotation.z; order=b0.rotation.order)
    @test [q.x, q.y, q.z, q.w] ≈ [0.0, 0.0, 0.14943813247359922, 0.9887710779360422] atol=1e-12
    @test [b0.scale.x, b0.scale.y, b0.scale.z] ≈ [1.0, 1.0, 1.0] atol=1e-12
    @test [b1.position.x, b1.position.y, b1.position.z] ≈ [0.0, 2.0, 0.0] atol=1e-12
    @test [b1.rotation.x, b1.rotation.y, b1.rotation.z] ≈ [0.0, 0.0, 0.0] atol=1e-12
    @test [b1.scale.x, b1.scale.y, b1.scale.z] ≈ [2.0, 2.0, 2.0] atol=1e-12
    @test Diff3D.skeleton_pose!(skeleton) === skeleton
    # getBoneByName, clone (Skeleton.js: new Skeleton(this.bones, this.boneInverses)).
    @test Diff3D.get_bone_by_name(skeleton, "tip") === b1
    @test Diff3D.get_bone_by_name(skeleton, "none") === nothing
    c = clone(skeleton)
    @test c.bones !== skeleton.bones && c.bones[1] === b0
    @test c.bind_inverses === skeleton.bind_inverses
    # normalizeSkinWeights: (1,2,0,1) -> (0.25,0.5,0,0.25); zeros -> (1,0,0,0).
    mesh.skin_weights[1] = (1.0, 2.0, 0.0, 1.0)
    mesh.skin_weights[2] = (0.0, 0.0, 0.0, 0.0)
    @test Diff3D.normalize_skin_weights!(mesh) === mesh
    @test mesh.skin_weights[1] == (0.25, 0.5, 0.0, 0.25)
    @test mesh.skin_weights[2] == (1.0, 0.0, 0.0, 0.0)
end

@testset "LOD removeLevel and getCurrentLevel (LOD.js)" begin
    lod = LOD()
    o1, o2, o3 = Object3D(), Object3D(), Object3D()
    add_lod_level!(lod, 0.0, o1)
    add_lod_level!(lod, 10.0, o2)
    add_lod_level!(lod, 20.0, o3)
    @test Diff3D.lod_current_level(lod) == 1      # three.js _currentLevel starts at 0
    camera = PerspectiveCamera()
    camera.position = Vec3(0.0, 0.0, 15.0)
    lod_update!(lod, camera)
    # Node: getCurrentLevel() == 1 (0-based) for a camera at distance 15.
    @test Diff3D.lod_current_level(lod, camera) == 2
    lod_update!(lod, 25.0)
    @test Diff3D.lod_current_level(lod) == 3
    # Node: removeLevel(10) -> true, removeLevel(11) -> false, two levels and
    # two children remain.
    @test Diff3D.lod_remove_level!(lod, 10) === true
    @test Diff3D.lod_remove_level!(lod, 11) === false
    @test length(lod.levels) == 2 && length(get_children(lod)) == 2
    @test get_parent(o2) === nothing
    @test Diff3D.lod_current_level(LOD()) == 0
    # An object shown by two levels stays a child until its last level goes.
    shared = LOD()
    s = Object3D()
    add_lod_level!(shared, 0.0, s)
    add_lod_level!(shared, 5.0, s)
    @test Diff3D.lod_remove_level!(shared, 0.0)
    @test get_parent(s) === shared && length(shared.levels) == 1
    @test Diff3D.lod_remove_level!(shared, 5.0)
    @test get_parent(s) === nothing && isempty(get_children(shared))
end

# Oracle: test/fixtures/core_data_curves_r186.json, written by three.js r186
# under Node. `from_diff3d[i].json` is three.js `toJSON()` after `fromJSON()`
# of `curve_to_json` of curve i below; `native` holds curves built in three.js.
const _CORE_CURVE_FIXTURE =
    Diff3D._json_parse(read(joinpath(@__DIR__, "fixtures", "core_data_curves_r186.json"), String))

function _core_curves()
    shape = Shape()
    move_to!(shape, 0.0, 0.0); line_to!(shape, 2.0, 0.0)
    quadratic_curve_to!(shape, 3.0, 1.0, 2.0, 2.0)
    bezier_curve_to!(shape, 1.5, 3.0, 0.5, 3.0, 0.0, 2.0)
    hole = Path()
    absarc!(hole, 1.0, 1.0, 0.25, 0.0, 2π, true)
    push!(shape.holes, hole)
    @atomic shape.uuid = _CORE_CURVE_FIXTURE["from_diff3d"][8]["json"]["uuid"]
    path3 = CurvePath([LineCurve3(Vec3(0.0, 0.0, 0.0), Vec3(1.0, 0.0, 0.0)),
                       CubicBezierCurve3(Vec3(1.0, 0.0, 0.0), Vec3(2.0, 1.0, 0.0),
                                         Vec3(2.0, 2.0, 1.0), Vec3(1.0, 3.0, 1.0))];
                      auto_close=true)
    return Any[
        LineCurve(Vec2(0.0, 1.0), Vec2(2.0, 3.5)),
        QuadraticBezierCurve3(Vec3(0.0, 0.0, 0.0), Vec3(1.0, 2.0, 0.5), Vec3(2.0, 0.0, 1.0)),
        EllipseCurve(0.5, -0.5, 2.0, 1.0, 0.25, 4.0, true, 0.3),
        SplineCurve([Vec2(0.0, 0.0), Vec2(1.0, 2.0), Vec2(3.0, 1.0), Vec2(4.0, 3.0)]),
        CatmullRomCurve([Vec3(0.0, 0.0, 0.0), Vec3(1.0, 2.0, 0.0), Vec3(3.0, 1.0, 1.0),
                         Vec3(4.0, 3.0, 2.0)]; curve_type=:chordal, closed=true, tension=0.25),
        NURBSCurve(2, [0.0, 0.0, 0.0, 1.0, 1.0, 1.0],
                   [Vec4(0.0, 0.0, 0.0, 1.0), Vec4(1.0, 2.0, 0.0, 2.0), Vec4(2.0, 0.0, 1.0, 1.0)]),
        path3,
        shape,
    ]
end

_core_point(p::Vec2) = [p.x, p.y]
_core_point(p::Vec3) = [p.x, p.y, p.z]

@testset "Curve JSON round trips through three.js (Curve.toJSON / fromJSON)" begin
    curves = _core_curves()
    for (curve, oracle) in zip(curves, _CORE_CURVE_FIXTURE["from_diff3d"])
        json = Diff3D.curve_to_json(curve)
        # three.js read every field and wrote the same object back.
        @test json == oracle["json"]
        # The dictionary survives a JSON text round trip.
        @test Diff3D._json_parse(sprint(Diff3D._gltfx_json, json)) == json
        # three.js evaluated the curve it read to the same point and length.
        @test _core_point(get_point(curve, 0.3)) ≈ oracle["point"] rtol=1e-12
        @test get_length(curve) ≈ oracle["length"] rtol=1e-12
        back = Diff3D.curve_from_json(oracle["json"])
        @test typeof(back) == typeof(curve)
        @test _core_point(get_point(back, 0.3)) ≈ oracle["point"] rtol=1e-12
        @test Diff3D.curve_to_json(back) == oracle["json"]
    end
    # three.js-built curves read into Diff3D (ArcCurve, CubicBezierCurve,
    # LineCurve3, CatmullRomCurve3 'catmullrom', a Shape with a hole).
    for oracle in _CORE_CURVE_FIXTURE["native"]
        curve = Diff3D.curve_from_json(oracle["json"])
        @test _core_point(get_point(curve, 0.3)) ≈ oracle["point"] rtol=1e-12 atol=1e-15
        @test get_length(curve) ≈ oracle["length"] rtol=1e-12
        expected = copy(oracle["json"])
        expected["type"] == "ArcCurve" && (expected["type"] = "EllipseCurve")
        @test Diff3D.curve_to_json(curve) == expected
        if curve isa Shape
            @test Diff3D.shape_uuid(curve) == oracle["json"]["uuid"]
            @test length(curve.holes) == 1 && curve.auto_close
            # CurvePath.getCurveLengths: [3, 5.986451045034272, 6.18..., 8.60...].
            @test Diff3D.get_curve_lengths(curve) ≈ oracle["curve_lengths"] rtol=1e-12
        end
    end
    @test Diff3D.get_curve_lengths(Path()) == Float64[]
    bad = copy(_CORE_CURVE_FIXTURE["native"][3]["json"])
    bad["arcLengthDivisions"] = 100.0
    @test_throws ArgumentError Diff3D.curve_from_json(bad)
    bad["arcLengthDivisions"] = 200.0
    bad["type"] = "NoSuchCurve"
    @test_throws ArgumentError Diff3D.curve_from_json(bad)
    @test_throws ArgumentError Diff3D.curve_from_json(Dict{String,Any}("type" => "LineCurve"))
    @test_throws ArgumentError Diff3D.curve_to_json(HeartCurve())
end

@testset "Curve clone/copy, Shape uuid, ShapePath color (Curve.js, Shape.js, ShapePath.js)" begin
    curves = _core_curves()
    for curve in curves
        c = clone(curve)
        @test typeof(c) == typeof(curve)
        @test get_point(c, 0.7) == get_point(curve, 0.7)
    end
    spline = curves[4]
    @test clone(spline).points == spline.points && clone(spline).points !== spline.points
    shape = curves[8]
    c = clone(shape)
    # Shape.copy clones the curves and holes; the clone has its own uuid.
    @test c.curves !== shape.curves && c.holes[1] !== shape.holes[1]
    @test length(c.holes) == 1 && c.current_point == shape.current_point
    @test Diff3D.shape_uuid(c) != Diff3D.shape_uuid(shape)
    id = Diff3D.shape_uuid(c)
    @test Diff3D.shape_uuid(c) === id
    # Concurrent first reads agree on one value.
    fresh = Shape()
    ids = fetch.([Threads.@spawn Diff3D.shape_uuid(fresh) for _ in 1:16])
    @test all(==(ids[1]), ids)
    d = Shape()
    did = Diff3D.shape_uuid(d)
    @test copy!(d, shape) === d
    @test Diff3D.shape_uuid(d) == did && length(d.curves) == length(shape.curves)
    @test d.curves[1] == shape.curves[1]
    p3 = curves[7]
    q = copy!(CurvePath{Vec3{Float64}}(), p3)
    @test q.auto_close && length(q.curves) == 2 && q.curves !== p3.curves
    @test clone(HeartCurve(2.0)) == HeartCurve(2.0)
    # three.js ShapePath.color defaults to white (Color(), ShapePath.js).
    @test ShapePath().color == Color3(1.0, 1.0, 1.0)
    @test ShapePath(color=Color3(1.0, 0.0, 0.0)).color == Color3(1.0, 0.0, 0.0)
end

# Oracle: three.js r186 under Node, `t.clone()` of a Texture, DataTexture
# and DepthTexture: same class, name copied, new uuid, shared
# source (DepthTexture.js:81-88 gives a new image object of the same size),
# mipmaps a new array of the same images, userData deep-copied
# (Texture.js:515 JSON round trip), version 0 -> 1 (needsUpdate = true,
# Texture.js:517); `dest.copy(t)` keeps dest.uuid. A new Texture has name ""
# and userData {}.
@testset "Texture name, uuid, user_data, clone and copy! (Texture.js:462-521)" begin
    img = rand(2, 2, 3)
    mip = rand(1, 1, 3)
    t = Texture(img; wrap_s=:clamp, mipmaps=[mip], offset=Vec2(0.25, 0.5), rotation=0.3,
                matrix_auto_update=false, max_anisotropy=4.0, tex_coord=1)
    @test t.name == "" && isempty(Diff3D.texture_user_data(t))
    t.name = "albedo"
    @atomic t.user_data = Dict{String,Any}("nested" => Dict{String,Any}("a" => 1), "b" => [1, 2])
    id = Diff3D.texture_uuid(t)
    @test Diff3D.texture_uuid(t) === id && occursin(r"^[0-9a-f-]{36}$", id)
    # Concurrent first reads agree on one value (uuid and user data).
    fresh = Texture(img)
    ids = fetch.([Threads.@spawn Diff3D.texture_uuid(fresh) for _ in 1:16])
    @test all(==(ids[1]), ids)
    dicts = fetch.([Threads.@spawn Diff3D.texture_user_data(fresh) for _ in 1:16])
    @test all(d -> d === dicts[1], dicts)
    c = clone(t)
    @test c isa Texture && c.name == "albedo" && Diff3D.texture_uuid(c) != id
    @test c.data === t.data
    @test c.mipmaps !== t.mipmaps && c.mipmaps[1] === mip
    ud = Diff3D.texture_user_data(c)
    @test ud == Diff3D.texture_user_data(t) && ud !== Diff3D.texture_user_data(t)
    @test ud["nested"] !== Diff3D.texture_user_data(t)["nested"]
    @test c.needs_update && !t.needs_update
    @test c.wrap_s === :clamp && c.offset == Vec2(0.25, 0.5) && c.rotation == 0.3
    @test !c.matrix_auto_update && c.matrix == t.matrix && c.max_anisotropy == 4.0 && c.tex_coord == 1
    # The clone samples like the source.
    @test sample_texture(c, 0.3, 0.6) == sample_texture(t, 0.3, 0.6)
    dest = Texture(rand(1, 1, 3))
    did = Diff3D.texture_uuid(dest)
    @test copy!(dest, t) === dest
    @test Diff3D.texture_uuid(dest) == did && dest.name == "albedo" && dest.data === img
    # DataTexture / DepthTexture are Textures; their clones keep the filters.
    d = DataTexture(rand(2, 2, 4))
    @test clone(d).filter === d.filter && clone(d).min_filter === :nearest
    z = DepthTexture(rand(2, 2))
    @test clone(z).data === z.data
    # Old positional constructor (18 fields) still builds a texture.
    p = Texture(img, :repeat, :repeat, :bilinear, :linear, :linear, Array{Float64,3}[], :srgb,
                Vec2(0.0, 0.0), Vec2(1.0, 1.0), 0.0, Vec2(0.0, 0.0), Mat3(), true,
                Diff3D._TEXTURE_MATRIX_INVALID_KEY, 0, 1.0, false)
    @test p.name == "" && (@atomic p.uuid) === nothing
    # CubeTexture: clone gives new faces over the same images (three.js shares
    # `source`). CubeTexture stays the 2.0 immutable value: two built from the
    # same faces are `===`, so the web export's IdDict still de-duplicates them.
    faces = ntuple(_ -> Texture(rand(2, 2, 3); wrap_s=:clamp, wrap_t=:clamp), 6)
    cube = CubeTexture(faces)
    cc = clone(cube)
    @test cc isa CubeTexture && cc !== cube
    @test all(cc.faces[i] !== faces[i] && cc.faces[i].data === faces[i].data for i in 1:6)
    dir = normalize(Vec3(0.3, 0.5, -0.8))
    @test sample_cube(cc, dir) == sample_cube(cube, dir)
    @test CubeTexture(faces) === cube && !ismutabletype(CubeTexture)
    @test length(IdDict(cube => 1, CubeTexture(faces) => 2)) == 1
    @test !hasmethod(Diff3D.texture_uuid, Tuple{CubeTexture})
end

# Oracle: test/fixtures/core_data_animation_r186.json, written by three.js
# r186 under Node: `from_diff3d.json` is AnimationClip.toJSON(AnimationClip.parse(
# clip_to_json(clip))) for the clip below (every track also bound with
# PropertyBinding.bind without a warning), `native` a clip built in three.js;
# `samples` are each track's createInterpolant().evaluate(t) at `sample_times`
# (Float32 storage, hence rtol 1e-6) and `value_sizes` its getValueSize().
const _CORE_ANIM_FIXTURE =
    Diff3D._json_parse(read(joinpath(@__DIR__, "fixtures", "core_data_animation_r186.json"), String))

function _core_anim_scene()
    root = Group(); root.name = "rig"
    cube = Mesh(BoxGeometry(), MeshStandardMaterial(map=Texture(rand(2, 2, 3))); name="cube",
                morph_target_influences=[0.0, 0.0], morph_target_names=["smile", "frown"])
    add!(root, cube)
    arm = Group(); arm.name = "arm.L"
    add!(root, arm)
    return root, cube, arm
end

function _core_anim_clip(root, cube, arm)
    times = [0.0, 0.5, 1.25, 2.0]
    v3 = [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 0.5, -0.25), Vec3(2.0, 1.5, 0.75), Vec3(0.5, 3.0, 1.0)]
    tracks = AbstractKeyframeTrack[
        KeyframeTrack(cube, "position", times, v3; interpolation=:step),
        KeyframeTrack(arm, "scale", times, v3; interpolation=:cubic),
        QuaternionKeyframeTrack(arm, "quaternion", times[1:3],
                                [Quaternion(0.0, 0.0, 0.0, 1.0), Quaternion(0.5, 0.5, 0.5, 0.5),
                                 Quaternion(0.0, 0.0, 1.0, 0.0)]),
        NumberKeyframeTrack(cube, "material.opacity", times, [1.0, 0.5, 0.25, 0.75];
                            interpolation=:cubic),
        NumberKeyframeTrack(cube, "morphTargetInfluences[frown]", times, [0.0, 1.0, 0.5, 0.0]),
        MorphWeightsKeyframeTrack(cube, "morphTargetInfluences", times[1:2],
                                  [[0.0, 1.0], [0.5, 0.25]]; interpolation=:step),
        KeyframeTrack(cube, "material.color", times[1:2], [Vec3(1.0, 0.0, 0.0), Vec3(0.0, 0.5, 1.0)]),
        NumberKeyframeTrack(cube, "position[y]", times, [0.0, 2.0, -1.0, 0.5]),
        KeyframeTrack(cube, "map.offset", times[1:2], [Vec3(0.0, 0.0, 0.0), Vec3(0.25, 0.5, 0.0)]),
        KeyframeTrack(root, "rotation", times[1:2], [Vec3(0.0, 0.0, 0.0), Vec3(0.5, 0.25, 1.0)]),
    ]
    return AnimationClip("walk", 2.5, tracks; blend_mode=:additive)
end

_core_flat(v::Real) = [Float64(v)]
_core_flat(v::Vec3) = [v.x, v.y, v.z]
_core_flat(q::Quaternion) = [q.x, q.y, q.z, q.w]
_core_flat(v::AbstractVector) = collect(Float64, v)

function _core_samples_match(track, expected, times)
    ok = true
    for (t, want) in zip(times, expected)
        got = _core_flat(sample_track(track, t))
        n = length(want)
        ok &= isapprox(got[1:n], Float64.(want); rtol=1e-6, atol=1e-7)
        ok &= all(iszero, got[n+1:end])
    end
    return ok
end

@testset "Clip and track JSON round trips through three.js (AnimationClip.js, KeyframeTrack.js)" begin
    fx = _CORE_ANIM_FIXTURE
    sample_times = Float64.(fx["sample_times"])
    root, cube, arm = _core_anim_scene()
    clip = _core_anim_clip(root, cube, arm)
    oracle = fx["from_diff3d"]
    json = Diff3D.clip_to_json(clip; uuid=oracle["json"]["uuid"],
                               user_data=Dict{String,Any}("tag" => "loop"))
    # three.js parsed every track and wrote the identical object back
    # (blendMode 2501, interpolation 2300 / 2302 only where not linear).
    @test json == oracle["json"]
    @test Diff3D._json_parse(sprint(Diff3D._gltfx_json, json)) == json
    @test [Diff3D.track_value_size(t) for t in clip.tracks] == [3, 3, 4, 1, 1, 2, 3, 1, 3, 3]
    for (tr, expected) in zip(clip.tracks, oracle["samples"])
        @test _core_samples_match(tr, expected, sample_times)
    end
    # Read back onto a fresh scene: same JSON, bound to the matching nodes.
    root2, cube2, arm2 = _core_anim_scene()
    back = Diff3D.clip_from_json(oracle["json"], root2)
    @test back.name == "walk" && back.duration == 2.5 && back.blend_mode === :additive
    @test Diff3D.clip_to_json(back; uuid=oracle["json"]["uuid"],
                              user_data=Dict{String,Any}("tag" => "loop")) == oracle["json"]
    @test [t.target for t in back.tracks] ==
          [cube2, arm2, arm2, cube2, cube2, cube2, cube2, cube2, cube2, root2]
    @test back.tracks[5].morph_name == "frown" && back.tracks[5].component == 2
    @test back.tracks[6] isa MorphWeightsKeyframeTrack && back.tracks[6].interpolation === :step
    @test back.tracks[2].interpolation === :cubic && back.tracks[1].interpolation === :step

    # A clip built in three.js, read into Diff3D.
    native = fx["native"]
    r3, c3, a3 = _core_anim_scene()
    nclip = Diff3D.clip_from_json(native["json"], r3)
    @test nclip.name == "idle" && nclip.duration == 2.0 && nclip.blend_mode === :normal
    @test [t.target for t in nclip.tracks] == [a3, r3, c3, c3, c3, c3, c3, c3]
    @test typeof.(nclip.tracks) == [KeyframeTrack, QuaternionKeyframeTrack, MorphWeightsKeyframeTrack,
                                    KeyframeTrack, NumberKeyframeTrack, KeyframeTrack,
                                    NumberKeyframeTrack, NumberKeyframeTrack]
    @test [Diff3D.track_value_size(t) for t in nclip.tracks] == [3, 4, 2, 3, 1, 3, 1, 1]
    @test Int.(native["value_sizes"]) == [3, 4, 2, 3, 1, 2, 1, 1]  # map.repeat is a Vector2
    for (tr, expected) in zip(nclip.tracks, native["samples"])
        @test _core_samples_match(tr, expected, sample_times)
    end
    # Written back: the same JSON, except that the root track (".quaternion",
    # an empty node name) is named after the root, which three.js also binds.
    expected = deepcopy(native["json"])
    expected["tracks"][2]["name"] = "rig.quaternion"
    @test Diff3D.clip_to_json(nclip; uuid=native["json"]["uuid"],
                              user_data=Dict{String,Any}("k" => 1)) == expected
    # Given the root, its track keeps the empty node name: three.js's own JSON.
    @test Diff3D.clip_to_json(nclip; uuid=native["json"]["uuid"],
                              user_data=Dict{String,Any}("k" => 1), root=r3) == native["json"]
    @test Diff3D.track_to_json(nclip.tracks[2]; root=r3)["name"] == ".quaternion"
    @test Diff3D.track_to_json(nclip.tracks[1]; root=r3)["name"] == "arm.L.position"
    # AnimationClip.parse: frameTime = 1 / (json.fps || 1), so fps 0 leaves the
    # times as they are (AnimationClip.js parse).
    zero_fps = Dict{String,Any}("fps" => 0, "tracks" => Any[
        Dict{String,Any}("name" => "cube.position", "type" => "vector", "times" => Any[0.0, 3.0],
                         "values" => Any[0.0, 0.0, 0.0, 1.0, 1.0, 1.0])])
    @test Diff3D.clip_from_json(zero_fps, r3).tracks[1].times == [0.0, 3.0]
    zero_fps["fps"] = -2
    @test_throws ArgumentError Diff3D.clip_from_json(zero_fps, r3)
    # AnimationClip.parse scales the times by 1 / fps and derives the duration.
    fps_json = Dict{String,Any}("name" => "f", "fps" => 4.0, "tracks" => Any[
        Dict{String,Any}("name" => "cube.position", "type" => "vector", "times" => Any[0.0, 2.0, 6.0],
                         "values" => Any[0.0, 0.0, 0.0, 1.0, 1.0, 1.0, 2.0, 2.0, 2.0])])
    fclip = Diff3D.clip_from_json(fps_json, r3)
    @test fclip.tracks[1].times == Float64.(fx["fps"]["times"]) == [0.0, 0.5, 1.5]
    @test fclip.duration == fx["fps"]["duration"] && fclip.name == fx["fps"]["name"]
    @test fclip.blend_mode === :normal
end

@testset "Track and clip clone, value size, JSON errors" begin
    root, cube, arm = _core_anim_scene()
    clip = _core_anim_clip(root, cube, arm)
    c = clone(clip)
    @test c.name == clip.name && c.duration == clip.duration && c.blend_mode === :additive
    for (a, b) in zip(c.tracks, clip.tracks)
        @test typeof(a) == typeof(b) && a.target === b.target && a.property === b.property
        @test a.times == b.times && a.times !== b.times && a.values == b.values && a.values !== b.values
    end
    @test c.tracks[6].values[1] !== clip.tracks[6].values[1]
    spline = CubicSplineKeyframeTrack(cube, :position, [0.0, 1.0], [Vec3(0.0, 0.0, 0.0), Vec3(1.0, 1.0, 1.0)],
                                      fill(Vec3(0.0, 0.0, 0.0), 2), fill(Vec3(0.0, 0.0, 0.0), 2))
    # three.js GLTFLoader keeps in-tangent, value, out-tangent per key.
    @test Diff3D.track_value_size(spline) == 9
    @test clone(spline).in_tangents == spline.in_tangents
    @test_throws ArgumentError Diff3D.track_to_json(spline)
    bad = Group(); bad.name = "a[0]"
    @test_throws ArgumentError Diff3D.track_to_json(KeyframeTrack(bad, :position, [0.0], [Vec3(0.0, 0.0, 0.0)]))
    good = Dict{String,Any}("name" => "cube.position", "type" => "vector", "times" => Any[0.0],
                            "values" => Any[1.0, 2.0, 3.0])
    @test Diff3D.track_from_json(good, root).target === cube
    for (key, value) in (("interpolation", 2303.0), ("interpolation", 9.0), ("type", "bool"),
                         ("type", "string"), ("name", "nobody.position"), ("name", "cube.materials[0].opacity"),
                         ("values", Any[1.0, 2.0]))
        j = copy(good); j[key] = value
        @test_throws ArgumentError Diff3D.track_from_json(j, root)
    end
    keys_form = copy(good); delete!(keys_form, "times")
    @test_throws ArgumentError Diff3D.track_from_json(keys_form, root)
    smooth_quat = Dict{String,Any}("name" => "arm.L.quaternion", "type" => "quaternion", "times" => Any[0.0],
                                   "values" => Any[0.0, 0.0, 0.0, 1.0], "interpolation" => 2302.0)
    @test_throws ArgumentError Diff3D.track_from_json(smooth_quat, root)
    @test_throws ArgumentError Diff3D.clip_from_json(Dict{String,Any}("tracks" => Any[good], "blendMode" => 7.0), root)
end

# Review additions. Oracles: three.js r186 under Node for the normalized
# reads (`new Vector3().fromBufferAttribute(new BufferAttribute(new
# Int16Array([16384, -32768, 32767]), 3, true), 0)` gives (16384 / 32767, -1, 1),
# MathUtils.denormalize Int16 = max(v / 32767, -1); Box3.setFromBufferAttribute
# and Color.fromBufferAttribute read through the same getX).
@testset "Normalized attributes reach every reader decoded" begin
    i16 = Diff3D.Int16BufferAttribute([16384, -32768, 32767, 0, 32767, -16384], 3, true)
    @test vec3_from_buffer_attribute(i16, 1) == Vec3(16384 / 32767, -1.0, 1.0)
    @test vec2_from_buffer_attribute(i16, 2) == Vec2(0.0, 1.0)
    u8 = Diff3D.Uint8BufferAttribute([255, 51, 0], 3, true)
    @test color_from_buffer_attribute(u8, 1) == Color3(1.0, 0.2, 0.0)
    box = box3_from_buffer_attribute(i16)
    @test box.min == Vec3(0.0, -1.0, -16384 / 32767) && box.max == Vec3(16384 / 32767, 1.0, 1.0)
    # The positional BufferGeometry constructors decode as set_attribute! does,
    # so no renderer, exporter or geometry operation sees raw integer codes.
    g = BufferGeometry([0.0, 0, 0, 1, 0, 0, 0, 1, 0], Float64[], Float64[], [1, 2, 3], 3, 1,
                       Dict{Symbol,BufferAttribute}(:color => Diff3D.Uint8BufferAttribute(fill(255, 9), 3, true)))
    @test g.attributes[:color] isa BufferAttribute{Float64} && !g.attributes[:color].normalized
    @test all(==(1.0), g.attributes[:color].data)
    # Raw (non-normalized) integer attributes keep their element type and values.
    @test vec3_from_buffer_attribute(BufferAttribute(UInt8[1, 2, 3], 3), 1) === Vec3{UInt8}(1, 2, 3)
    # Values a typed array cannot take, and non-numbers, raise ArgumentError.
    @test_throws ArgumentError Diff3D.attribute_set_x!(BufferAttribute([1], 1), 1, 1.5)
    @test_throws ArgumentError Diff3D.attribute_set_x!(BufferAttribute([1], 1), 1, NaN)
    @test_throws ArgumentError Diff3D.attribute_set_x!(Diff3D.Uint8BufferAttribute(1, 1), 1, "x")
    @test_throws ArgumentError Diff3D.Uint8BufferAttribute(Any["a"], 1)
    @test_throws ArgumentError Diff3D.Float32BufferAttribute(-1, 3)
end

@testset "TextGeometry parameters and curve JSON nesting bound" begin
    font_path = tempname() * ".typeface.json"
    write(font_path, """{"familyName":"U","resolution":1000,"ascender":900,"descender":-100,
      "glyphs":{"A":{"ha":1200,"x_min":0,"x_max":1000,"o":"m 0 0 l 1000 0 l 1000 1000 l 0 1000"}}}""")
    font = load_font(font_path)
    g = TextGeometry(font, "AA"; size=2.0, depth=0.5)
    p = Diff3D.geometry_parameters(g)
    @test p.font === font && p.text == "AA" && p.size == 2.0 && p.depth == 0.5
    @test p.curve_segments == 8 && !p.bevel_enabled && p.triangulation === :ear_clip
    @test Diff3D.geometry_parameters(TextGeometry("A", font; triangulation=:earcut)).triangulation === :earcut
    @test Diff3D.geometry_parameters(TextGeometry(font, "")).text == ""
    rm(font_path)
    nested = Dict{String,Any}("type" => "LineCurve", "v1" => Any[0, 0], "v2" => Any[1, 0])
    for _ in 1:100_000
        nested = Dict{String,Any}("type" => "CurvePath", "autoClose" => false, "curves" => Any[nested])
    end
    @test_throws ArgumentError Diff3D.curve_from_json(nested)
end
