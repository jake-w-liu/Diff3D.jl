using Test, Diff3D, ForwardDiff

# Regression tests for the soft rasterizer's background floor (deep-debug
# finding XB-1). `_soft_pixel_color` used to add eps to the background weight
# on the scale of the reference m, the nearest candidate face. A nearer face
# whose padded bounding box holds the pixel but whose coverage there is zero or
# tiny then set m, a farther face that fully covers the pixel had relative
# weight exp(-dz/γ) below eps, and the pixel turned into the background as
# γ -> 0. Now a zero-coverage face does not set m, and the floor is
# eps * S / C (S = Σ c_i d_i, C = Σ c_i), so a barely-covering face cannot
# hide a covering one; with one covering face S / C = 1 and nothing changes.

# Identity view-projection: NDC x maps to screen (x + 1) W / 2, NDC y to
# (1 - y) H / 2, and z is the NDC depth.
const SG_VP = Mat4{Float64}((1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0, 0, 0, 0, 0, 1.0))
const SG_RED = Color3(1.0, 0.0, 0.0)
const SG_GREEN = Color3(0.0, 1.0, 0.0)
const SG_BLUE = Color3(0.0, 0.0, 1.0)

# Far red triangle covering the whole 9x9 image at depth 0.5, and a near blue
# right triangle at depth -0.5 in the upper-left half of the box [-0.4, 0.4]^2.
# The centre pixel (5, 5), at NDC (0, 0), lies in the near triangle's bounding
# box but 0.169 px outside its hypotenuse.
const SG_FAR = [Vec3(-3.0, -3.0, 0.5), Vec3(3.0, -3.0, 0.5), Vec3(0.0, 3.0, 0.5)]
const SG_NEAR = [Vec3(-0.4, -0.4, -0.5), Vec3(-0.4, 0.4, -0.5), Vec3(0.3, 0.4, -0.5)]

sg_screen(v, W, H) = Diff3D._soft_project_clip_to_screen(
    Diff3D.mat4_transform_vec4(SG_VP, Vec4(v.x, v.y, v.z, 1.0)), Float64(W), Float64(H))

# The pixel stage in the relative-depth form (`use_relative_depth`), which
# `soft_render` selects at small depth temperatures; the forms are mathematically
# equivalent, so this renders the same image model at ordinary γ.
function sg_relative_render(triangles, colors, σ, γ, bg, W, H; eps=1e-8)
    screen = [Diff3D._soft_screen_triangle(sg_screen(t[1], W, H), sg_screen(t[2], W, H),
                                           sg_screen(t[3], W, H), c, σ, γ, eps, true, W, H)
              for (t, c) in zip(triangles, colors)]
    return Diff3D._soft_render_screen(Float64, screen, length(screen), W, H, σ, γ, bg,
                                      eps, true, nothing)
end

function sg_render(triangles, colors, σ, γ, form; bg=SG_GREEN, W=9, H=9)
    form === :relative && return sg_relative_render(triangles, colors, σ, γ, bg, W, H)
    vertices = reduce(vcat, triangles)
    faces = [(3i - 2, 3i - 1, 3i) for i in eachindex(triangles)]
    return soft_render(vertices, faces, colors, SG_VP, W, H,
                       SoftRasterizerConfig(sigma=σ, gamma=γ, bg_color=bg))
end

Base.@kwdef struct SGOrdinaryWeightCase
    gamma::Float64 = 0.01
    gap::Float64 = 70.0
    epsilon::Float64 = 1e-8
    flipped::Bool = false
    background_dominant::Bool = false
    inverted::Bool = false
    hdr::Bool = false
    background_only::Bool = false
end

const SG_WEIGHT_TRIANGLE = (Vec3(-0.8, -0.8, 0.0), Vec3(0.8, -0.8, 0.0), Vec3(0.0, 0.8, 0.0))

function (case::SGOrdinaryWeightCase)(p)
    T = eltype(p)
    gamma = T(case.gamma)
    eps = T(case.epsilon) * (one(T) + p[2])
    dark = Color3(case.hdr ? -1.6e308 : 0.0, 0.0, 0.0)
    bright = case.hdr ? Color3(1.6e308, 0.0, 0.0) : SG_RED
    surface_color, background_color = case.inverted ? (dark, bright) : (bright, dark)
    if case.background_dominant
        triangle = (Vec3(0.35, -0.4, 0.0), Vec3(0.85, -0.4, 0.0), Vec3(0.35, 0.6, 0.0))
        screen = map(v -> sg_screen(v, 8, 8), triangle)
        d = signed_distance_to_triangle(3.5, 3.5, screen[1].x, screen[1].y,
            screen[2].x, screen[2].y, screen[3].x, screen[3].y)
        sigma = T(-d / case.gap) * (one(T) + p[1])
        vertices = Vec3{T}[convert(Vec3{T}, v) for v in triangle]
        colors = [surface_color]
    else
        sigma = T(0.1)
        far_red = (T(case.gap) + p[1]) * gamma
        depths = case.flipped ? (far_red, zero(T)) : (zero(T), far_red)
        vertices = [Vec3(T(v.x), T(v.y), depth) for depth in depths for v in SG_WEIGHT_TRIANGLE]
        colors = case.flipped ? [surface_color, background_color] : [background_color, surface_color]
    end
    faces = [(3i - 2, 3i - 1, 3i) for i in eachindex(colors)]
    bg_color = if case.background_only
        Color3(zero(T), one(T) + p[3], zero(T))
    else
        Color3(background_color.r + p[3], background_color.g, background_color.b)
    end
    config = SoftRasterizerConfig(; sigma, gamma, eps, bg_color)
    image = soft_render(vertices, faces, colors, SG_VP, 8, 8, config)
    return image[4, 4, case.background_only ? 2 : 1]
end

@testset "Ordinary mixtures preserve the lighter contribution" begin
    cases = (SGOrdinaryWeightCase(),
             SGOrdinaryWeightCase(flipped=true),
             SGOrdinaryWeightCase(gap=36, flipped=true),
             SGOrdinaryWeightCase(gamma=1e-310),
             SGOrdinaryWeightCase(gamma=1e-310, flipped=true),
             SGOrdinaryWeightCase(gamma=0.001, gap=92, background_dominant=true),
             SGOrdinaryWeightCase(gamma=0.001, gap=92, background_dominant=true, inverted=true),
             SGOrdinaryWeightCase(inverted=true),
             SGOrdinaryWeightCase(flipped=true, inverted=true),
             SGOrdinaryWeightCase(gamma=1e-310, flipped=true, inverted=true),
             SGOrdinaryWeightCase(flipped=true, inverted=true, hdr=true),
             SGOrdinaryWeightCase(epsilon=1e-18, flipped=true, inverted=true))
    p = zeros(3)
    wide = BigFloat.(p)
    for case in cases
        expected = Float64(case(wide))
        gradient = Float64.(ForwardDiff.gradient(case, wide))
        @test case.inverted ? expected == (case.hdr ? 1.6e308 : 1.0) : 0.0 < expected < 1e-14
        @test !iszero(gradient[2])
        @test gradient[3] > 0.0
        @test case(p) ≈ expected rtol=5e-12
        @test all(isapprox.(ForwardDiff.gradient(case, p), gradient; rtol=5e-12))
        @test all(isapprox.(reverse_gradient(case, p), gradient; rtol=5e-12))
    end
end

@testset "The physical background retains its depth derivative beside the floor" begin
    case = SGOrdinaryWeightCase(; epsilon=1e-18, flipped=true, inverted=true)
    background_sensitivity(phase) = ForwardDiff.derivative(
        bg -> case([phase, zero(phase), bg]), zero(phase))

    screen = map(v -> sg_screen(v, 8, 8), SG_WEIGHT_TRIANGLE)
    distance = signed_distance_to_triangle(3.5, 3.5, screen[1].x, screen[1].y,
        screen[2].x, screen[2].y, screen[3].x, screen[3].y)
    coverage = sigmoid_approx(BigFloat(distance) / BigFloat(0.1))
    decay = exp(-BigFloat(case.gap))
    physical = exp(-inv(BigFloat(case.gamma)))
    surface = coverage * (1 + decay)
    floor = BigFloat(case.epsilon) * surface / (2coverage)
    denominator = surface + physical + floor
    # For equal face coverages, F = eps*S/C and dS/dphase = -coverage*decay.
    # Differentiating (B + F)/(S + B + F) leaves -B*dS/dphase / denominator².
    expected = Float64(physical * coverage * decay / denominator^2)
    @test Float64(physical + floor) == Float64(floor) > 0.0
    @test expected > 0.0
    @test Float64(ForwardDiff.derivative(background_sensitivity, BigFloat(0))) ≈ expected rtol=5e-12
    @test ForwardDiff.derivative(background_sensitivity, 0.0) ≈ expected rtol=5e-12

    background_only = SGOrdinaryWeightCase(; epsilon=case.epsilon, flipped=true, background_only=true)
    @test ForwardDiff.gradient(background_only, zeros(3))[1] ≈ expected rtol=5e-12
    @test reverse_gradient(background_only, zeros(3))[1] ≈ expected rtol=5e-12
end

@testset "A subnormal floor retains its epsilon derivative" begin
    function pixel(p)
        T = eltype(p)
        triangle = (Vec3(-0.8, -0.8, 0.0), Vec3(0.8, -0.8, 0.0), Vec3(0.0, 0.8, 0.0))
        vertices = [convert(Vec3{T}, v) for _ in 1:3 for v in triangle]
        config = SoftRasterizerConfig(sigma=0.1, gamma=0.001, eps=T(nextfloat(0.0)) + p[1])
        return soft_render(vertices, [(1, 2, 3), (4, 5, 6), (7, 8, 9)], fill(SG_RED, 3),
                           SG_VP, 8, 8, config)[4, 4, 1]
    end
    expected = Float64.(ForwardDiff.gradient(pixel, BigFloat[0]))
    @test expected[1] < -0.3
    @test ForwardDiff.gradient(pixel, [0.0]) ≈ expected rtol=5e-12
    @test reverse_gradient(pixel, [0.0]) ≈ expected rtol=5e-12
end

sg_screen_tris(triangles, colors, σ, γ, eps, relative, W, H) =
    [Diff3D._soft_screen_triangle(sg_screen(t[1], W, H), sg_screen(t[2], W, H),
                                  sg_screen(t[3], W, H), c, σ, γ, eps, relative, W, H)
     for (t, c) in zip(triangles, colors)]

# Pixel (px, py) under the floor before this change, w_bg = d_bg + eps, for
# pixels whose nearest candidate has non-zero coverage (passes 1 and 2 of
# `_soft_pixel_color`, in the same order and with the same helpers). Returns
# the colour, S against that reference and the number of covering faces. With
# one covering face, evaluate the same mixture from its weighted sum in high precision.
function sg_old_floor_pixel(tris, px, py, σ, γ, eps, bg, relative)
    background = relative ? 1.0 : -1.0 / γ
    m = background
    for t in tris
        Diff3D._soft_covers(t, px, py) || continue
        relative ? (t.depth < m && (m = t.depth)) : (t.logit > m && (m = t.logit))
    end
    total = 0.0
    average = Color3(0.0, 0.0, 0.0)
    covering = 0
    for t in tris
        Diff3D._soft_covers(t, px, py) || continue
        @assert !Diff3D._soft_is_faded(t.area, eps)
        d = Diff3D._signed_distance_to_triangle_area(px - 0.5, py - 0.5, t.s1.x, t.s1.y,
                                                     t.s2.x, t.s2.y, t.s3.x, t.s3.y, t.area)
        c = sigmoid_approx(d / σ)
        c == 0 || (covering += 1)
        weight = c * (relative ? Diff3D._soft_relative_depth_weight(m, t.depth, γ) :
                      exp(t.logit - m))
        next = total + weight
        average = iszero(total) ? t.color :
            Diff3D._stable_color_lerp(average, t.color, weight / next)
        total = next
    end
    iszero(total) && return bg, total, covering
    w_bg = (relative ? Diff3D._soft_relative_depth_weight(m, 1.0, γ) : exp(background - m)) + eps
    if covering == 1
        surface, background = BigFloat(total), BigFloat(w_bg)
        mix(a, b) = Float64((surface * a + background * b) / (surface + background))
        return Color3(mix(average.r, bg.r), mix(average.g, bg.g), mix(average.b, bg.b)),
               total, covering
    end
    return Diff3D._stable_color_lerp(average, bg, w_bg / (total + w_bg)), total, covering
end

@testset "A zero-coverage nearer face does not turn a covered pixel into the background" begin
    σ = 1e-4
    # Preconditions: the near triangle is a candidate of the centre pixel (its
    # padded integer bounding box holds it) and its coverage there is exactly
    # zero (sigmoid(-0.169 / 1e-4) underflows).
    near = Diff3D._soft_screen_triangle(sg_screen.(SG_NEAR, 9, 9)..., SG_BLUE,
                                        σ, 1e-2, 1e-8, false, 9, 9)
    @test Diff3D._soft_covers(near, 5, 5)
    d = signed_distance_to_triangle(4.5, 4.5, near.s1.x, near.s1.y, near.s2.x,
                                    near.s2.y, near.s3.x, near.s3.y)
    @test -0.17 < d < -0.16
    @test sigmoid_approx(d / σ) == 0.0
    for form in (:logit, :relative), γ in (1e-2, 1e-4, 1e-8)
        both = sg_render([SG_FAR, SG_NEAR], [SG_RED, SG_BLUE], σ, γ, form)
        alone = sg_render([SG_FAR], [SG_RED], σ, γ, form)
        # The near face covers pixel (4, 4) (centre 0.8 px inside both legs),
        # so it is rendered; the far face alone is red at the centre.
        @test both[4, 4, 3] > 0.99
        @test isapprox(alone[5, 5, :], [1.0, 0.0, 0.0]; atol=1e-7)
        # A face with zero coverage contributes nothing: the centre pixel is
        # exactly the far face rendered alone (before the fix it was the
        # green background for every γ here).
        @test both[5, 5, :] == alone[5, 5, :]
    end
    # soft_render's own relative-depth form (1/γ overflows).
    both = sg_render([SG_FAR, SG_NEAR], [SG_RED, SG_BLUE], σ, 1e-310, :logit)
    alone = sg_render([SG_FAR], [SG_RED], σ, 1e-310, :logit)
    @test both[5, 5, :] == alone[5, 5, :]
    @test isapprox(both[5, 5, :], [1.0, 0.0, 0.0]; atol=1e-7)
end

@testset "A barely-covering nearer face does not hide the covering face" begin
    # At σ = 1e-3 the near face's coverage at the centre pixel is
    # sigmoid(-169.3), about 3e-74: tiny but not zero, so it is the reference.
    σ = 1e-3
    near = Diff3D._soft_screen_triangle(sg_screen.(SG_NEAR, 9, 9)..., SG_BLUE,
                                        σ, 1e-2, 1e-8, false, 9, 9)
    d = signed_distance_to_triangle(4.5, 4.5, near.s1.x, near.s1.y, near.s2.x,
                                    near.s2.y, near.s3.x, near.s3.y)
    c_near = sigmoid_approx(d / σ)
    @test 0 < c_near < 1e-70
    dz = 1.0   # depth 0.5 (far) - depth -0.5 (near)
    # In the floor-free softmax the far face has weight 1 and the near face
    # c_near exp(dz/γ), so the near face takes the pixel once that exceeds 1,
    # below γ* = dz / -log(c_near) ≈ 5.9e-3. That is the image model at fixed
    # σ, not a defect. Blue fraction r / (1 + r), r = c_near exp(dz/γ); the
    # background weight exp(-0.5/γ) <= e^-50 and the floor (about 1e-8 of the
    # pixel) are below the tolerance.
    γ_star = dz / -log(c_near)
    for form in (:logit, :relative),
        γ in (1e-2, γ_star / 0.98, γ_star / 0.995, γ_star, γ_star / 1.005, γ_star / 1.02, 1e-3, 1e-4)
        image = sg_render([SG_FAR, SG_NEAR], [SG_RED, SG_BLUE], σ, γ, form)
        blue = 1 / (1 + exp(-(log(c_near) + dz / γ)))
        @test isapprox(image[5, 5, :], [1 - blue, 0.0, blue]; atol=1e-6)
    end
    # At γ = 1e-2 the covering far face wins (before the change the floor,
    # scaled by the near reference, made the pixel the green background).
    for form in (:logit, :relative)
        image = sg_render([SG_FAR, SG_NEAR], [SG_RED, SG_BLUE], σ, 1e-2, form)
        @test image[5, 5, 1] > 1 - 1e-7 && image[5, 5, 2] < 1e-7
    end
end

# Derivative scene. Red F1 and green F2 share the vertical edge x = δ (NDC),
# 2e-3 px right of the centre pixel's centre, so at σ = 4e-3 both cover it
# partially (sigmoid(±0.5)) and every input kind has a derivative there. The
# blue N lies nearer (depth -0.5); its padded bounding box holds the centre
# pixel, 3.5 px from its hypotenuse. At σ = 4e-3 its coverage there,
# sigmoid(-875), is exactly zero, so N owns the pass-1 reference and is
# dropped; at σ = 0.1 it is sigmoid(-35) ≈ 6e-16, so N is the reference. eps =
# 1e-3 makes the floor eps * S / C, with both its S and C adjoints, a sizeable
# part of the pixel. Parameters: N's vertices 19:27 and colour 34:36 last
# among the geometry and colours; then σ, γ, eps, bg.
const SG_DELTA = 2e-3 / 4.5
const SG_PARAMS = [SG_DELTA, -3.0, 0.5, SG_DELTA, 3.0, 0.52, -3.0, 0.0, 0.48,
                   SG_DELTA, -3.0, 0.56, 3.0, 0.0, 0.55, SG_DELTA, 3.0, 0.54,
                   -0.9, 0.2, -0.5, -0.9, 0.9, -0.45, -0.2, 0.9, -0.55,
                   0.9, 0.2, 0.1, 0.2, 0.8, 0.3, 0.1, 0.3, 0.9,
                   4e-3, 0.05, 1e-3, 0.05, 0.6, 0.4]
const SG_N_PARAMS = vcat(19:27, 34:36)
const SG_WEIGHTS = [sin(0.37i + 0.11j + 0.7c) for i in 1:9, j in 1:9, c in 1:3]

function sg_derivative_image(p, form; with_near=true)
    T = eltype(p)
    count = with_near ? 3 : 2
    vertices = [Vec3(p[3i - 2], p[3i - 1], p[3i]) for i in 1:3count]
    colors = [Color3(p[27 + 3i - 2], p[27 + 3i - 1], p[27 + 3i]) for i in 1:count]
    gamma = form === :relative ? T(1e-310) : p[38]
    config = SoftRasterizerConfig(sigma=p[37], gamma=gamma, eps=p[39],
                                  bg_color=Color3(p[40], p[41], p[42]))
    faces = [(3i - 2, 3i - 1, 3i) for i in 1:count]
    return soft_render(vertices, faces, colors, convert(Mat4{T}, SG_VP), 9, 9, config)
end

sg_centre(p, form; with_near=true) =
    sum(sg_derivative_image(p, form; with_near)[5, 5, :] .* [0.3, -0.5, 0.7])

# Central differences with steps scaled to each parameter (σ and γ are small).
function sg_central_differences(f, p)
    g = similar(p)
    for i in eachindex(p)
        h = i in (37, 38) ? 1e-6 * p[i] : 1e-7
        plus = copy(p); plus[i] += h
        minus = copy(p); minus[i] -= h
        g[i] = (f(plus) - f(minus)) / (plus[i] - minus[i])
    end
    return g
end

sg_expand(q) = vcat(q[1:18], zeros(eltype(q), 9), q[19:24], zeros(eltype(q), 3), q[25:30])

sg_normwise(a, b) = maximum(abs, a .- b) / maximum(abs, b)

@testset "Soft derivatives follow the covering reference face" begin
    for σ in (4e-3, 0.1)
        p = copy(SG_PARAMS)
        p[37] = σ
        # N is a candidate of the centre pixel; its coverage there is exactly
        # zero at σ = 4e-3 and tiny but non-zero at σ = 0.1.
        n_tri = Diff3D._soft_screen_triangle(
            sg_screen(Vec3(p[19], p[20], p[21]), 9, 9), sg_screen(Vec3(p[22], p[23], p[24]), 9, 9),
            sg_screen(Vec3(p[25], p[26], p[27]), 9, 9), SG_BLUE, p[37], p[38], p[39], false, 9, 9)
        @test Diff3D._soft_covers(n_tri, 5, 5)
        c_n = sigmoid_approx(signed_distance_to_triangle(4.5, 4.5, n_tri.s1.x, n_tri.s1.y,
            n_tri.s2.x, n_tri.s2.y, n_tri.s3.x, n_tri.s3.y) / σ)
        @test σ == 4e-3 ? c_n == 0.0 : 0 < c_n < 1e-12
        shared = setdiff(eachindex(p), SG_N_PARAMS)
        for form in (:logit, :relative)
            centre = q -> sg_centre(q, form)
            forward = ForwardDiff.gradient(centre, p)
            reverse = reverse_gradient(centre, p)
            @test all(isfinite, forward) && all(isfinite, reverse)
            # The two AD modes differentiate the same branch choices; the
            # fused reverse pullback carries the floor's S / C adjoints.
            @test sg_normwise(reverse, forward) <= 1e-9
            # Central differences of the Float64 renderer agree.
            @test sg_normwise(sg_central_differences(centre, p), forward) <= 1e-6
            if iszero(c_n)
                # N has no influence: no derivative (before the fix its depths
                # received the reference's eps-floor derivative), and the
                # pixel and its gradient are exactly those of the scene
                # without N. `sg_expand` re-inserts unused N slots, so
                # `without` sees F1, F2 and the scalars at the same positions.
                @test all(iszero, forward[SG_N_PARAMS])
                @test all(iszero, reverse[SG_N_PARAMS])
                without = q -> sg_centre(sg_expand(q), form; with_near=false)
                @test sg_centre(p, form) == without(p[shared])
                @test forward[shared] == ForwardDiff.gradient(without, p[shared])
                @test reverse[shared] == reverse_gradient(without, p[shared])
            else
                # N's tiny coverage enters through the softmax and C.
                @test any(!iszero, forward[19:27])
            end
            # Whole image: the reference changes at other pixels of N's box too.
            image = q -> sum(sg_derivative_image(q, form) .* SG_WEIGHTS)
            @test sg_normwise(reverse_gradient(image, p), ForwardDiff.gradient(image, p)) <= 1e-9
        end
    end
end

@testset "Reverse derivatives stay finite when the reference coverage is subnormal" begin
    # σ puts the near face's coverage at the centre pixel near e^-730, a
    # subnormal number; at γ = 1e-3 the far face's relative depth weight
    # e^-1000 underflows to zero. Then S = c_near and the denominator are
    # subnormal and 1 / denom overflows; the fused pullback must not form it
    # (it gave Inf * 0 = NaN). The derivatives here are rounding-level: the
    # floor eps * S / C itself underflows, so the two AD modes need not agree
    # beyond that. Parameters: the 18 vertex coordinates of both faces.
    near = Diff3D._soft_screen_triangle(sg_screen.(SG_NEAR, 9, 9)..., SG_BLUE,
                                        1e-3, 1e-3, 1e-8, false, 9, 9)
    d = signed_distance_to_triangle(4.5, 4.5, near.s1.x, near.s1.y, near.s2.x,
                                    near.s2.y, near.s3.x, near.s3.y)
    σ = -d / 730
    @test 0 < sigmoid_approx(d / σ) < floatmin(Float64)
    p = [c for v in vcat(SG_FAR, SG_NEAR) for c in (v.x, v.y, v.z)]
    for form in (:logit, :relative)
        function centre(q)
            triangles = [[Vec3(q[9k + 3i - 2], q[9k + 3i - 1], q[9k + 3i]) for i in 1:3] for k in 0:1]
            T = eltype(q)
            colors = [Color3{T}(1, 0, 0), Color3{T}(0, 0, 1)]
            vertices = reduce(vcat, triangles)
            γ = form === :relative ? T(1e-310) : T(1e-3)
            config = SoftRasterizerConfig(sigma=T(σ), gamma=γ, bg_color=Color3{T}(0, 1, 0))
            image = soft_render(vertices, [(1, 2, 3), (4, 5, 6)], colors,
                                convert(Mat4{T}, SG_VP), 9, 9, config)
            return sum(image[5, 5, :] .* [0.3, -0.5, 0.7])
        end
        # c_near exp(dz/γ) is huge, so the near face takes the pixel.
        @test isapprox(centre(p), 0.7; atol=1e-7)
        @test all(isfinite, ForwardDiff.gradient(centre, p))
        @test all(isfinite, reverse_gradient(centre, p))
    end
end

function sg_scaled_depth_pixel(p, gamma)
    T = eltype(p)
    floor = (Vec3(-0.8, -0.8, 0.0), Vec3(0.8, -0.8, 0.0), Vec3(0.0, 0.8, 0.0))
    vertices = Vec3{T}[Vec3(T(v.x), T(v.y), face == 1 ? zero(T) : p[1] * gamma)
                       for face in 1:2 for v in floor]
    colors = [Color3(1.0, 0.0, 0.0), Color3(0.0, 0.0, 1.0)]
    config = SoftRasterizerConfig(sigma=0.1, gamma=(one(T) + p[2]) * gamma)
    return soft_render(vertices, [(1, 2, 3), (4, 5, 6)], colors, Mat4(), 8, 8, config)[4, 4, 1]
end

@testset "Subnormal depth derivatives preserve dimensionless perturbations" begin
    normal(p) = sg_scaled_depth_pixel(p, 0.01)
    subnormal(p) = sg_scaled_depth_pixel(p, 4e-309)
    for x in (-0.3, 0.0, 0.3)
        p = [x, 0.2]
        @test subnormal(p) ≈ normal(p) rtol=1e-12
        expected = ForwardDiff.gradient(normal, p)
        @test abs(expected[1]) > 0.1
        @test ForwardDiff.gradient(subnormal, p) ≈ expected rtol=1e-12
        @test reverse_gradient(subnormal, p) ≈ expected rtol=1e-12
        @test ForwardDiff.hessian(subnormal, p) ≈ ForwardDiff.hessian(normal, p) rtol=1e-12
    end
end

function sg_underflowed_depth_pixel(p, flipped, gamma_base, gap)
    T = eltype(p)
    near, far = zero(T), T(gap * gamma_base) + p[1]
    depths = flipped ? (far, near) : (near, far)
    triangle = (Vec3(-0.8, -0.8, 0.0), Vec3(0.8, -0.8, 0.0), Vec3(0.0, 0.8, 0.0))
    vertices = Vec3{T}[Vec3(T(v.x), T(v.y), depth) for depth in depths for v in triangle]
    dark, red = Color3(0.0, 0.0, 0.0), Color3(1.0, 0.0, 0.0)
    colors = flipped ? [red, dark] : [dark, red]
    config = SoftRasterizerConfig(sigma=0.1, gamma=T(gamma_base) + p[2])
    return soft_render(vertices, [(1, 2, 3), (4, 5, 6)], colors, Mat4(), 8, 8, config)[4, 4, 1]
end

@testset "Depth tails retain representable derivatives" begin
    p = [0.0, 0.0]
    for flipped in (false, true), gamma in (1e-310, 1e-300), gap in (740.0, 800.0)
        pixel(q) = sg_underflowed_depth_pixel(q, flipped, gamma, gap)
        # BigFloat differentiates the unrounded exponential in the logit form.
        expected, expected_hessian = setprecision(BigFloat, 256) do
            wide = BigFloat.(p)
            (Float64.(ForwardDiff.gradient(pixel, wide)), Float64.(ForwardDiff.hessian(pixel, wide)))
        end
        @test gap == 800.0 ? pixel(p) === 0.0 : issubnormal(pixel(p))
        @test expected[1] < 0 < expected[2]
        @test all(isapprox.(ForwardDiff.gradient(pixel, p), expected; rtol=5e-12))
        @test all(isapprox.(reverse_gradient(pixel, p), expected; rtol=5e-12))
        @test all(isapprox.(ForwardDiff.hessian(pixel, p), expected_hessian; rtol=5e-12))
    end
end

function sg_pixel_with_depth_scale(p, gamma, scale, offset, flipped;
                                   base_depth=0.0, temperature_seed=0.0)
    T = eltype(p)
    base = T(base_depth)
    other = base + T(offset) + p[1] * T(scale)
    depths = flipped ? (other, base) : (base, other)
    floor = (Vec3(-0.8, -0.8, 0.0), Vec3(0.8, -0.8, 0.0), Vec3(0.0, 0.8, 0.0))
    vertices = [Vec3(T(v.x), T(v.y), d) for d in depths for v in floor]
    colors = flipped ? [SG_BLUE, SG_RED] : [SG_RED, SG_BLUE]
    config = SoftRasterizerConfig(sigma=0.1, gamma=T(gamma) + p[1] * T(temperature_seed))
    image = soft_render(vertices, [(1, 2, 3), (4, 5, 6)], colors, Mat4(), 8, 8, config)
    return image[4, 4, 1]
end

@testset "Forward depth weight intermediates can exceed the pixel derivative range" begin
    for flipped in (false, true), (gamma, scale) in ((4e-309, 1.0), (8e-309, 4.0), (1e-307, 40.0))
        pixel(p) = sg_pixel_with_depth_scale(p, gamma, scale, 0.0, flipped)
        expected = Float64.(ForwardDiff.gradient(pixel, BigFloat[0]))
        @test 0 < expected[1] < floatmax(Float64)
        @test ForwardDiff.gradient(pixel, [0.0]) ≈ expected rtol=1e-12
    end

    pixel_hessian(p) = sg_pixel_with_depth_scale(p, 4e-309, 1e-154, 8e-310, false)
    expected = Float64.(ForwardDiff.hessian(pixel_hessian, BigFloat[0]))
    @test isfinite(expected[1]) && abs(expected[1]) > 1e306
    @test ForwardDiff.hessian(pixel_hessian, [0.0]) ≈ expected rtol=1e-12

    unrepresentable(p) = sg_pixel_with_depth_scale(p, 1e-310, 1.0, 0.0, false)
    @test_throws OverflowError ForwardDiff.gradient(unrepresentable, [0.0])

    uniform_depth(p) = sg_pixel_with_depth_scale(
        p, 1e-200, 0.0, 0.0, false; base_depth=0.5, temperature_seed=1.0)
    @test ForwardDiff.gradient(uniform_depth, [0.0]) == [0.0]
end

# All fixture variants share a ForwardDiff tag and compiled render path.
Base.@kwdef struct SGEffectiveCase
    flipped::Bool = false
    inactive::Bool = false
    one_face::Bool = false
    faded::Bool = false
    gap::Float64 = 800.0
    direct_depth::Bool = false
    base_gamma::Float64 = 1e-310
    coverage_logit::Float64 = -730.0
    red_intensity::Float64 = 1.0
    channel::Int = 1
end

(case::SGEffectiveCase)(p) = sg_effective_pixel(p, case)[case.channel]

function sg_effective_pixel(p, case::SGEffectiveCase)
    T = eltype(p)
    near_points = case.faded ?
        (Vec3(0.35, -0.4, 0.0), Vec3(0.39, -0.4, 0.0), Vec3(0.35, -0.365, 0.0)) :
        (Vec3(0.35, -0.4, 0.0), Vec3(0.85, -0.4, 0.0), Vec3(0.35, 0.6, 0.0))
    screen = map(v -> Diff3D._soft_project_clip_to_screen(Vec4(v.x, v.y, v.z, 1.0),
                                                         8.0, 8.0), near_points)
    distance = signed_distance_to_triangle(3.5, 3.5, screen[1].x, screen[1].y,
        screen[2].x, screen[2].y, screen[3].x, screen[3].y)
    # A representable subnormal coverage in the near triangle.
    sigma = T(distance / case.coverage_logit) * (one(T) + p[3])
    gamma_base = T(case.base_gamma)
    gamma = gamma_base * (one(T) + p[2])
    gap = T(case.gap)
    far_depth = case.direct_depth ? gap * gamma_base + p[1] : (gap + p[1]) * gamma_base
    near = Vec3{T}[convert(Vec3{T}, v) for v in near_points]
    far = Vec3{T}[Vec3(T(-0.8), T(-0.8), far_depth),
                  Vec3(T(0.8), T(-0.8), far_depth), Vec3(zero(T), T(0.8), far_depth)]
    dark, red = Color3(0.0, 0.0, 0.0), Color3(case.red_intensity, 0.0, 0.0)
    if case.one_face
        vertices, colors = near, [red]
    elseif case.flipped
        vertices, colors = [far; near], [red, dark]
    else
        vertices, colors = [near; far], [dark, red]
    end
    if case.inactive
        # Its candidate box contains the pixel but coverage rounds to zero.
        append!(vertices, map(v -> v + Vec3(T(0.1), zero(T), T(-0.1)), near_points))
        push!(colors, Color3(0.9, 0.8, 0.7))
    end
    faces = [(3i - 2, 3i - 1, 3i) for i in eachindex(colors)]
    eps = T(case.one_face ? 1e-310 : 0.04) * (one(T) + p[4])
    config = SoftRasterizerConfig(sigma=sigma, gamma=gamma, eps=eps,
                                  bg_color=Color3(0.0, 0.3, 0.25))
    return soft_render(vertices, faces, colors, Mat4(), 8, 8, config)[4, 4, :]
end

@testset "Effective normalization keeps contributions below the raw weight range" begin
    p = zeros(4)
    for flipped in (false, true)
        red = SGEffectiveCase(; flipped)
        green = SGEffectiveCase(; flipped, channel=2)
        wide_p = BigFloat.(p)
        reference = Float64.(sg_effective_pixel(wide_p, red))
        pixel = sg_effective_pixel(p, red)
        @test 0 < reference[1] < 1e-28
        @test reference[2] ≈ 0.3 * (0.04 / 1.04)
        @test all(isapprox.(pixel, reference; rtol=5e-12))
        @test sg_effective_pixel(p, SGEffectiveCase(; flipped, inactive=true)) == pixel
        @test all(isapprox.(ForwardDiff.gradient(red, p),
                           Float64.(ForwardDiff.gradient(red, wide_p)); rtol=5e-12, atol=1e-43))
        @test all(isapprox.(reverse_gradient(red, p),
                           Float64.(ForwardDiff.gradient(red, wide_p)); rtol=5e-12, atol=1e-43))
        @test all(isapprox.(ForwardDiff.hessian(red, p),
                           Float64.(ForwardDiff.hessian(red, wide_p)); rtol=5e-12, atol=1e-43))
        @test all(isapprox.(ForwardDiff.gradient(green, p),
                           Float64.(ForwardDiff.gradient(green, wide_p)); rtol=5e-12, atol=1e-15))
        @test all(isapprox.(reverse_gradient(green, p),
                           Float64.(ForwardDiff.gradient(green, wide_p)); rtol=5e-12, atol=1e-15))
    end
    # A single face keeps the constant epsilon in the original depth units.
    single_red = SGEffectiveCase(one_face=true)
    @test all(isapprox.(sg_effective_pixel(p, single_red),
                       Float64.(sg_effective_pixel(BigFloat.(p), single_red)); rtol=5e-12))
    single_gradient = Float64.(ForwardDiff.gradient(single_red, BigFloat.(p)))
    @test ForwardDiff.gradient(single_red, p) ≈ single_gradient rtol=5e-12
    @test reverse_gradient(single_red, p) ≈ single_gradient rtol=5e-12
    # The area fade contributes to the epsilon derivative.
    faded = SGEffectiveCase(base_gamma=1e-3, faded=true)
    @test faded(p) ≈ Float64(faded(BigFloat.(p))) rtol=5e-12
    expected_faded = Float64.(ForwardDiff.gradient(faded, BigFloat.(p)))
    @test all(isapprox.(ForwardDiff.gradient(faded, p), expected_faded; rtol=5e-12))
    @test all(isapprox.(reverse_gradient(faded, p), expected_faded; rtol=5e-12))
    # This tail still rounds to zero after normalization, but its direct
    # depth derivative is resurrected by division by gamma.
    tail = SGEffectiveCase(gap=1500.0, direct_depth=true)
    tail_reference = Float64(ForwardDiff.gradient(tail, BigFloat.(p))[1])
    @test tail(p) === 0.0
    @test tail_reference < 0.0
    @test ForwardDiff.gradient(tail, p)[1] ≈ tail_reference rtol=5e-12
    @test reverse_gradient(tail, p)[1] ≈ tail_reference rtol=5e-12
end

@testset "Wide replay retains the effective coverage model" begin
    p = zeros(4)
    for flipped in (false, true)
        red = SGEffectiveCase(; flipped, gap=744.6, direct_depth=true,
                              coverage_logit=-744.6, red_intensity=1e-200)
        expected = Float64(ForwardDiff.gradient(red, BigFloat.(p))[1])
        @test isfinite(expected) && expected < -1e109
        @test ForwardDiff.gradient(red, p)[1] ≈ expected rtol=5e-12
        @test reverse_gradient(red, p)[1] ≈ expected rtol=5e-12
        green = SGEffectiveCase(; flipped, gap=744.6, direct_depth=true,
                                coverage_logit=-744.6, red_intensity=1e-200, channel=2)
        @test iszero(ForwardDiff.gradient(green, p)[1])
        @test iszero(reverse_gradient(green, p)[1])
        @test iszero(ForwardDiff.gradient(green, BigFloat.(p))[1])
    end
end

function sg_edge_coverage(p, sigma, shift_scale, flipped)
    T = eltype(p)
    x = T(-0.125) + T(shift_scale) * p[1]
    points = [Vec3(x, T(-0.8), zero(T)), Vec3(T(0.9), T(-0.8), zero(T)),
              Vec3(x, T(0.9), zero(T))]
    face = flipped ? (3, 2, 1) : (1, 2, 3)
    config = SoftRasterizerConfig(sigma=T(sigma) * (one(T) + p[2]),
                                  gamma=T(0.1), eps=T(0.1))
    return soft_render(points, [face], [SG_RED], Mat4(), 8, 8, config)
end

@testset "Coverage differentiates through a pixel exactly on an edge" begin
    # The x=-0.125 edge projects through pixel (4, 4). Increasing x moves
    # the edge four pixels per NDC unit and decreases the sigmoid argument.
    background_weight = exp(-10) + 0.1
    for flipped in (false, true), (sigma, scale) in ((0.1, 0.1), (1e-310, 1e-310), (1e-310, 1e-30))
        pixel(p) = sg_edge_coverage(p, sigma, scale, flipped)[4, 4, 1]
        expected = [-background_weight / (0.5 + background_weight)^2 * (scale / sigma), 0.0]
        @test ForwardDiff.gradient(pixel, zeros(2)) ≈ expected rtol=1e-12
        @test reverse_gradient(pixel, zeros(2)) ≈ expected rtol=1e-12
        if issubnormal(sigma)
            # Seven pixel centres fall exactly on the moved edge. At this
            # sigma the off-edge coverage derivatives round to zero.
            image_sum(p) = sum(sg_edge_coverage(p, sigma, scale, flipped))
            @test ForwardDiff.gradient(image_sum, zeros(2)) ≈ 7 .* expected rtol=1e-12
            @test reverse_gradient(image_sum, zeros(2)) ≈ 7 .* expected rtol=1e-12
        end
    end
end

function sg_camera()
    camera = PerspectiveCamera(fov=0.8, aspect=1.0, near=0.1, far=50.0)
    camera.position = Vec3(0.0, 0.0, 4.0)
    look_at!(camera, Vec3(0.0, 0.0, 0.0))
    return camera
end

function sg_lit_scene(kind)
    scene = Scene()
    add!(scene, DirectionalLight(position=Vec3(1.0, 2.0, 3.0)))
    material = MeshLambertMaterial(color=Color3(0.8, 0.8, 0.8))
    if kind === :sphere
        add!(scene, Mesh(SphereGeometry(radius=1.0), material))
    else
        mesh = Mesh(BoxGeometry(), material)
        mesh.rotation = Euler(0.4, 0.5, 0.0)
        add!(scene, mesh)
    end
    return scene
end

# Interior pixels (the hard pixel and its 8 neighbours belong to the object)
# whose soft colour differs from render! by more than 0.02.
function sg_differing_interior(scene, camera, target, σ, γ)
    image = soft_render_scene(scene, camera, 40, 40; sigma=σ, gamma=γ)
    count = 0
    for y in 2:39, x in 2:39
        all(target.depth[y + dy, x + dx] < Inf for dy in -1:1, dx in -1:1) || continue
        maximum(abs.(image[y, x, :] .- target.color[y, x, :])) > 0.02 && (count += 1)
    end
    return count
end

@testset "soft_render_scene converges to render! as gamma shrinks at small sigma" begin
    # Flat-shaded neighbouring faces differ in colour; adjacent faces' padded
    # bounding boxes hold each interior pixel, and at σ = 1e-7 their coverage
    # there is exactly zero (a pixel centre 7.5e-5 px or more outside a face
    # gives sigmoid(<= -745)). Before the fix those nearer non-covering
    # neighbours set the reference, so pixels turned towards the background
    # as γ shrank (sphere: 0 differing at γ = 1e-3, hundreds at 1e-4 and 1e-6).
    # Now the count falls monotonically and reaches zero; at γ = 1e-2 nearby
    # faces blend legitimately (depth gaps comparable to γ).
    camera = sg_camera()
    for kind in (:sphere, :box)
        scene = sg_lit_scene(kind)
        target = RenderTarget(40, 40)
        render!(target, scene, camera)
        counts = [sg_differing_interior(scene, camera, target, 1e-7, γ)
                  for γ in (1e-2, 1e-3, 1e-4, 1e-6, 1e-8)]
        @test issorted(counts; rev=true)
        @test counts[end] == 0
    end
end

@testset "Pixels with one covering face keep the eps floor; others move by at most eps / (S + eps)" begin
    # No candidate of these renders has zero coverage (σ >= 0.3 with a
    # bounding-box margin of max(3σ, 1) px), so the exact-zero rule is inactive
    # and the floor is the only change. With b = d_bg and r = S / C <= 1 the
    # background fraction moves from (b + eps) / (S + b + eps) to
    # (b + eps r) / (S + b + eps r), a difference of at most eps / (S + eps);
    # colours lie in [0, 1], so that bounds each channel. Exactly one covering
    # face gives r = 1 and keeps the original floor formula.
    disjoint = [[Vec3(-0.9, -0.9, 0.2), Vec3(-0.2, -0.8, 0.3), Vec3(-0.6, -0.1, 0.25)],
                [Vec3(0.3, 0.3, -0.4), Vec3(0.9, 0.2, -0.3), Vec3(0.5, 0.9, -0.35)]]
    scenes = ((disjoint, [Color3(0.9, 0.2, 0.1), Color3(0.1, 0.3, 0.8)], 0.5, 0.05, 24),
              ([SG_FAR, SG_NEAR], [SG_RED, SG_BLUE], 0.3, 1e-4, 9),
              ([SG_FAR, SG_NEAR], [SG_RED, SG_BLUE], 0.3, 0.05, 9))
    bg = Color3(0.2, 0.6, 0.4)
    counts = zeros(Int, 4)   # no-face, single-face, multi-face, changed multi-face pixels
    for (triangles, colors, σ, γ, W) in scenes, relative in (false, true), eps in (1e-8, 1e-3)
        tris = sg_screen_tris(triangles, colors, σ, γ, eps, relative, W, W)
        image = Diff3D._soft_render_screen(Float64, tris, length(tris), W, W, σ, γ, bg,
                                           eps, relative, nothing)
        for py in 1:W, px in 1:W
            old, total, covering = sg_old_floor_pixel(tris, px, py, σ, γ, eps, bg, relative)
            new = image[py, px, :]
            if covering == 0
                counts[1] += 1
                @test new == [bg.r, bg.g, bg.b]
            elseif covering == 1
                counts[2] += 1
                # The Float64 weight ratio and interpolation can each round.
                @test all(isapprox.(new, [old.r, old.g, old.b]; rtol=4 * Base.eps(Float64)))
            else
                counts[3] += 1
                change = maximum(abs, new .- [old.r, old.g, old.b])
                change > 0 && (counts[4] += 1)
                @test change <= eps / (total + eps) * (1 + 1e-12) + 1e-15
            end
        end
    end
    # All pixel categories occur, and the floor does move multi-face pixels.
    @test all(>(0), counts)
end
