using Test, Diff3D, ForwardDiff
using LinearAlgebra: LinearAlgebra, lmul!, mul!

@testset "ADVar zero and one predicates keep dependent values on the tape" begin
    A = [1.0 2.0; 3.0 4.0]
    B = [0.5, -1.0]
    C0 = [0.3, 0.7]
    # s(α, β) = sum(α A B + β C0): ∂s/∂α = sum(A B) = -4 and ∂s/∂β = sum(C0) = 1
    # for every α and β. LinearAlgebra's mul! skips the scaling when
    # isone(α) and the accumulation when iszero(β).
    scaled(z) = (T = eltype(z); C = T.(C0); mul!(C, A, T.(B), z[1], z[2]); sum(C))
    @test reverse_gradient(scaled, [1.0, 0.0]) ≈ [-4.0, 1.0] atol=1e-12
    @test reverse_gradient(scaled, [1.5, 0.5]) ≈ [-4.0, 1.0] atol=1e-12
    # u(s, v) = sum(s v): ∂u/∂s = sum(v); lmul! returns early when isone(s).
    scale_vector(z) = (v = collect(z[2:3]); lmul!(z[1], v); sum(v))
    @test reverse_gradient(scale_vector, [1.0, 2.0, 3.0]) ≈ [5.0, 1.0, 1.0] atol=1e-12
    # ∂(x / |x|)₃/∂x at the unit vector e₃ is zero in every component.
    unit_z(z) = LinearAlgebra.normalize(z)[3]
    @test reverse_gradient(unit_z, [0.0, 0.0, 1.0]) ≈ [0.0, 0.0, 0.0] atol=1e-12
    @test reverse_gradient(unit_z, [0.0, 0.6, 0.8]) ≈
          ForwardDiff.gradient(unit_z, [0.0, 0.6, 0.8]) atol=1e-12
    seen = Bool[]
    reverse_gradient([1.0, 0.0]) do z
        push!(seen, isone(z[1]), iszero(z[2]), isone(z[1] * 1.0), iszero(z[2] + 0.0))
        z[1] + z[2]
    end
    @test seen == [false, false, false, false]
    # hypot of three arguments tests its scale by value: at the origin it keeps
    # a one-sided derivative instead of dividing zero by zero.
    @test reverse_gradient(z -> hypot(z[1], 0.0, 0.0), [0.0]) == [1.0]
    @test reverse_gradient(z -> hypot(z[1], z[2], z[3]), [3.0, -4.0, 12.0]) ≈
          [3.0, -4.0, 12.0] ./ 13.0 rtol=1e-14
    @test reverse_gradient(z -> hypot(z[1], z[2], z[3]), [1e200, 2e200, -1e200]) ≈
          [1.0, 2.0, -1.0] ./ sqrt(6.0) rtol=1e-14
    @test reverse_gradient(z -> hypot(z[1], 2.0, z[2]) + hypot(1.5, z[1], z[2]), [3.0, -4.0]) ≈
          ForwardDiff.gradient(z -> hypot(z[1], 2.0, z[2]) + hypot(1.5, z[1], z[2]), [3.0, -4.0]) rtol=1e-14
    @test hypot(ADVar(Inf), ADVar(1.0), ADVar(NaN)).val == Inf
    @test isnan(hypot(ADVar(NaN), ADVar(1.0), ADVar(2.0)).val)
    @test reverse_gradient(z -> Diff3D.norm(Vec3(z[1], z[2], z[3])), [0.0, 0.0, 0.0]) ==
          [1.0, 0.0, 0.0]
    # Constants keep the value-based answer, inside and outside a gradient pass.
    @test iszero(zero(ADVar)) && isone(one(ADVar))
    @test iszero(ADVar(0.0)) && isone(ADVar(1.0)) && !iszero(ADVar(2.0))
    constants = Bool[]
    reverse_gradient([3.0]) do z
        c = convert(ADVar, 2.0) - 2.0
        push!(constants, iszero(c), isone(c + 1.0), iszero(zero(z[1])), isone(one(z[1])))
        z[1]
    end
    @test constants == [true, true, true, true]
    # A fused soft-render output depends on the vertices it was rendered from.
    vp = mat4_orthographic(-1.0, 1.0, -1.0, 1.0, 0.1, 10.0)
    flags = Bool[]
    reverse_gradient([-0.5, -0.5, 0.5, -0.5, 0.0, 0.5]) do p
        verts = [Vec3{ADVar}(p[1], p[2], -1.0), Vec3{ADVar}(p[3], p[4], -1.0),
                 Vec3{ADVar}(p[5], p[6], -1.0)]
        image = soft_render(verts, [(1, 2, 3)], [Color3{ADVar}(1.0, 0.0, 0.0)], vp, 4, 4,
                            SoftRasterizerConfig(sigma=1.0))
        push!(flags, any(iszero, image), any(isone, image))
        sum(image)
    end
    @test flags == [false, false]
end

@testset "Reverse adjoints retain their exponent through scale changes" begin
    γ = 1e-310
    identity_scale(p) = (p[1] * γ) / γ
    overflow_then_scale(p) = ((p[1] * 1e-300) * 1e200) * 1e200
    underflow_then_scale(p) = ((p[1] * 1e300) * 1e-200) * 1e-200
    function cancelling_sum(p)
        z = p[1] * 1e-300
        negative = -(z * 1e308)
        return z * 1e308 + z * 1e308 + negative
    end
    @test reverse_gradient(identity_scale, [0.0]) ≈ [1.0] rtol=2e-15
    @test reverse_gradient(overflow_then_scale, [0.0]) ≈ [1e100] rtol=2e-15
    @test reverse_gradient(underflow_then_scale, [1.0]) ≈ [1e-100] rtol=2e-15
    @test reverse_gradient(cancelling_sum, [0.0]) ≈ [1e8] rtol=2e-15
    @test reverse_gradient(p -> sqrt(p[1]), [0.0]) == [Inf]

    largest_exponent = typemax(Int)
    seed = Diff3D._ADWide(Diff3D._FloatRepresentation(0.75, largest_exponent, true))
    log_decay = -Float64(largest_exponent) * log(2.0)
    expected = setprecision(BigFloat, 256) do
        Float64(BigFloat(0.75) * exp(BigFloat(log_decay) + largest_exponent * log(BigFloat(2))))
    end
    @test Float64(Diff3D._ad_wide_scale_decay(seed, log_decay)) ≈ expected rtol=2e-12

    for (loss, baseline) in ((loss_l1, 0.5), (loss_mse, 0.25))
        target = zeros(1, 1, 1)
        objective(p) = ((loss(reshape([0.5 + p[1] * 1e-300], 1, 1, 1), target) -
                         baseline) * 1e200) * 1e200
        @test reverse_gradient(objective, [0.0]) ≈ [1e100] rtol=2e-15
    end

    nested(p) = identity_scale(p) * only(reverse_gradient(identity_scale, [p[1].val]))
    @test reverse_gradient(nested, [0.0]) ≈ [1.0] rtol=2e-15
    @test_throws ErrorException reverse_gradient([0.0]) do p
        identity_scale(p)
        error("stop after recording a wide partial")
    end
    state = Diff3D._ad_tape_state()
    @test isempty(state.stack) && isempty(state.pullbacks) && isempty(state.ranges)
    @test reverse_gradient(identity_scale, [0.0]) ≈ [1.0] rtol=2e-15
end

@testset "Soft pixel pullbacks keep extended depth and seed adjoints" begin
    function pixel(p, gamma, shift; offset=0, red=1.0)
        T = eltype(p)
        flat = (Vec3(-0.8, -0.8, 0.0), Vec3(0.8, -0.8, 0.0), Vec3(0.0, 0.8, 0.0))
        z = T(offset) + p[1] * shift
        vertices = Vec3{T}[Vec3(T(v.x), T(v.y), face == 1 ? zero(T) : z)
                            for face in 1:2 for v in flat]
        colors = [Color3(red, 0.0, 0.0), Color3(0.0, 0.0, 1.0)]
        config = SoftRasterizerConfig(sigma=0.1, gamma=gamma)
        return soft_render(vertices, [(1, 2, 3), (4, 5, 6)], colors, Mat4(), 8, 8, config)[4, 4, 1]
    end
    p = [0.0]
    γ = 1e-310
    reparameterized(q) = pixel(q, γ, γ)
    reference = ForwardDiff.gradient(reparameterized, p)
    @test only(reference) ≈ 0.25 rtol=1e-7
    @test reverse_gradient(reparameterized, p) ≈ reference rtol=2e-13

    ordinary(q) = pixel(q, 0.1, γ)
    baseline = ordinary(p)
    scaled(q) = ((ordinary(q) - baseline) * 1e200) * 1e200
    @test reverse_gradient(scaled, p) ≈ ForwardDiff.gradient(scaled, p) rtol=1e-12

    tail(q) = pixel(q, eltype(q)(γ), γ; offset=800e-310)
    tail_baseline = tail(p)
    scaled_tail(q) = ((tail(q) - tail_baseline) * 1e200) * 1e200
    tail_reference = setprecision(BigFloat, 256) do
        Float64.(ForwardDiff.gradient(scaled_tail, BigFloat.(p)))
    end
    @test only(tail_reference) > 0
    @test reverse_gradient(scaled_tail, p) ≈ tail_reference rtol=1e-11

    far(q) = pixel(q, γ, γ; offset=0.01)
    far_baseline = far(p)
    scaled_far(q) = ((far(q) - far_baseline) * 1e200) * 1e200
    @test reverse_gradient(scaled_far, p) == ForwardDiff.gradient(scaled_far, p) == [0.0]

    hdr(q) = pixel(q, 0.1, 1e-300; red=1e200)
    hdr_baseline = hdr(p)
    hdr_objective(q) = (hdr(q) - hdr_baseline) * 1e200
    hdr_reference = ForwardDiff.gradient(hdr_objective, p)
    @test all(isfinite, hdr_reference) && only(hdr_reference) > 0
    @test reverse_gradient(hdr_objective, p) ≈ hdr_reference rtol=1e-12

    dim(q) = pixel(q, 0.1, 1e300; red=1e-250)
    dim_baseline = dim(p)
    dim_objective(q) = (dim(q) - dim_baseline) * 1e-100
    dim_reference = ForwardDiff.gradient(dim_objective, p)
    @test all(isfinite, dim_reference) && only(dim_reference) > 0
    @test reverse_gradient(dim_objective, p) ≈ dim_reference rtol=1e-12
end

@testset "ADVar promotes with BigFloat" begin
    # Base's promote_rule(BigFloat, <:Real) = BigFloat used to disagree with
    # promote_rule(ADVar, <:Real) = ADVar and recurse until the stack overflowed.
    @test promote_type(ADVar, BigFloat) === ADVar
    @test promote_type(BigFloat, ADVar) === ADVar
    # d/dy atan(y, 1.5) = 1.5 / (y² + 1.5²) = 0.6 at y = 0.5.
    @test reverse_gradient(x -> atan(x[1], big(1.5)), [0.5]) ≈ [0.6] rtol=1e-14
    @test reverse_gradient(x -> clamp(x[1], big(0.0), big(1.0)), [0.5]) == [1.0]
    @test reverse_gradient(x -> x[1] * big(2.0) + big(1.0), [0.5]) == [2.0]
    @test reverse_gradient(x -> x[1]^big(3.0), [2.0]) ≈ [12.0] rtol=1e-14
    @test reverse_gradient(x -> big(2.0)^x[1], [3.0]) ≈ [8 * log(2.0)] rtol=1e-14
end

@testset "ADVar rules for cotd, acot, acsch and asech" begin
    derivative(f, x) = reverse_gradient(z -> f(z[1]), [x])[1]
    # d/dx cotd(x) = -(π/180)(1 + cotd(x)²); Base's inv(tand(x)) chain gave 0 at 90.
    @test derivative(cotd, 90.0) ≈ -π / 180 rtol=1e-14
    @test derivative(cotd, 30.0) ≈ -(π / 180) * (1 + cotd(30.0)^2) rtol=1e-13
    # d/dx acot(x) = -1/(1 + x²); the atan(1/x) chain underflowed to 0.
    @test derivative(acot, 1e-200) == -1.0
    @test derivative(acot, 2.0) ≈ -0.2 rtol=1e-14
    @test derivative(acot, 1e200) ≈ -1e-400 atol=0.0     # underflows to -0.0, finite
    @test isfinite(derivative(acot, 1e200))
    # d/dx acsch(x) = -1/(|x| sqrt(1 + x²)) and d/dx asech(x) = -1/(x sqrt(1 - x²)).
    @test derivative(acsch, 1e-200) ≈ -1e200 rtol=1e-14
    @test derivative(acsch, -2.0) ≈ -1 / (2 * sqrt(5.0)) rtol=1e-14
    @test derivative(asech, 1e-200) ≈ -1e200 rtol=1e-14
    @test derivative(asech, 0.5) ≈ -1 / (0.5 * sqrt(0.75)) rtol=1e-14
    for (f, points) in ((cotd, (12.5, -77.0, 200.0)), (acot, (0.3, -4.0)),
                        (acsch, (0.3, -4.0)), (asech, (0.2, 0.9)))
        for x in points
            @test derivative(f, x) ≈ ForwardDiff.derivative(f, x) rtol=1e-12
            @test reverse_value_gradient(z -> f(z[1]), [x])[1] == f(x)
        end
    end
end

@testset "ADVar isequal agrees with its hash" begin
    @test !isequal(ADVar(0.0), ADVar(-0.0))
    @test hash(ADVar(0.0)) != hash(ADVar(-0.0))
    @test isequal(ADVar(NaN), ADVar(NaN))
    @test hash(ADVar(NaN)) == hash(ADVar(NaN))
    @test isequal(ADVar(1.5), 1.5) && isequal(1.5, ADVar(1.5))
    @test !isequal(ADVar(0.0), -0.0) && !isequal(-0.0, ADVar(0.0))
    @test length(unique([ADVar(2.0), ADVar(2.0), ADVar(NaN), ADVar(NaN)])) == 2
    @test ADVar(0.0) == ADVar(-0.0)          # == stays value-based
end

@testset "soft render gradient on a triangle edge is the interior derivative" begin
    # An odd width puts world x = 0 on the centres of pixel column 5, so the
    # edge a-c (x = p) passes exactly through pixel centres at p = 0.
    width, height = 9, 8
    vp = mat4_orthographic(-1.0, 1.0, -1.0, 1.0, 0.1, 10.0)
    function coverage(p, counterclockwise)
        T = eltype(p)
        a = Vec3{T}(p[1], 0.0, -1.0)
        b = Vec3{T}(1.0, 0.0, -1.0)
        c = Vec3{T}(p[2], 1.0, -1.0)
        verts = counterclockwise ? [a, b, c] : [a, c, b]
        image = soft_render(verts, [(1, 2, 3)], [Color3{T}(1.0, 0.0, 0.0)], vp,
                            width, height, SoftRasterizerConfig(sigma=1.0))
        return sum(image)
    end
    total(g) = g[1] + g[2]
    for counterclockwise in (true, false)
        f = p -> coverage(p, counterclockwise)
        # The winding only reorders the edge arithmetic: equal to rounding
        # (x86 runners differ in the last bit).
        @test f([0.0, 0.0]) ≈ coverage([0.0, 0.0], !counterclockwise) rtol = 1e-14
        # Just left of zero the on-edge pixels are strictly inside the triangle.
        interior = total(reverse_gradient(f, [-1e-12, -1e-12]))
        exterior = total(reverse_gradient(f, [1e-12, 1e-12]))
        @test abs(interior - exterior) > 1.0          # a real kink
        on_edge = total(reverse_gradient(f, [0.0, 0.0]))
        @test on_edge ≈ interior rtol=1e-9
    end
    # The helper returns the same value as point_line_distance for both
    # orientations and every sign of the edge function.
    for (px, area) in ((0.25, 1.0), (0.25, -1.0), (-0.25, 1.0), (-0.25, -1.0),
                       (0.0, 1.0), (0.0, -1.0))
        d = ForwardDiff.Dual(px, 1.0)
        got = Diff3D._soft_inside_line_distance(d, 0.5, 0.0, 0.0, 0.0, 1.0, area)
        @test ForwardDiff.value(got) == point_line_distance(px, 0.5, 0.0, 0.0, 0.0, 1.0)
        @test !signbit(ForwardDiff.value(got))
    end
end
