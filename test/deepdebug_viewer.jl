using Test, Diff3D

# Deep-debug wave 2: the exported WebGL viewer against three.js r186. Nothing in Julia parses
# the viewer, so each test pins the corrected source and, where node is installed, runs the
# viewer's own functions (or its GLSL transcribed to JavaScript) and compares them with
# three.js r186 numbers or with Diff3D's Julia implementation. The pixel values cited beside
# the expectations were read from headless Chromium (SwiftShader) rendering the exported page
# and a three.js r186 page of the same scene.

_ddv_viewer_html() = Diff3D._webgl_html("{\"cases\":[]}", "deepdebug-viewer")

# The exported page for `cases`, as save_webgl_html writes it.
function _ddv_page(cases)
    mktempdir() do dir
        path = joinpath(dir, "page.html")
        save_webgl_html(path, cases; chrome=false)
        return read(path, String)
    end
end

# The top-level viewer function `name`: its one line, or through the line that closes it at
# the viewer's two-space indentation.
function _ddv_function(html::AbstractString, name::AbstractString)
    lines = split(html, '\n')
    first = findfirst(line -> startswith(line, "  function $name("), lines)
    first === nothing && error("viewer function $name not found")
    endswith(rstrip(lines[first]), "}") && return String(lines[first])
    last = findnext(==("  }"), lines, first + 1)
    last === nothing && error("viewer function $name is not closed")
    return join(lines[first:last], "\n")
end

_ddv_has_function(html::AbstractString, name::AbstractString) =
    any(line -> startswith(line, "  function $name("), split(html, '\n'))

# Runs `body` (JavaScript printing one JSON value) under node after `prelude` and the named
# viewer functions; nothing when node is not installed.
function _ddv_node_json(html::AbstractString, names, body::AbstractString; prelude::AbstractString="")
    node = Sys.which("node")
    node === nothing && return nothing
    path = tempname() * ".js"
    try
        write(path, prelude * "\n" * join((_ddv_function(html, n) for n in names), "\n") * "\n" * body)
        return Diff3D._json_parse(read(`$node $path`, String))
    finally
        rm(path; force=true)
    end
end

@testset "exported background clears in the output colour space" begin
    html = _ddv_viewer_html()
    # three.js WebGLBackground.setClear (:239-243) converts scene.background to the output
    # colour space (getUnlitUniformColorSpace, UniformsUtils.js:128-136) with
    # ColorManagement.LinearToSRGB (:211-215); the clear colour is never tone-mapped.
    @test _ddv_has_function(html, "backgroundClearColor")
    @test !occursin("gl.clearColor(active.background[0]", html)
    @test count("gl.clearColor(bg[0],bg[1],bg[2],1)", html) == 2
    if _ddv_has_function(html, "backgroundClearColor")
        r = _ddv_node_json(html, ["linearToSrgb", "backgroundClearColor"], """
            const out={};
            out.srgb=backgroundClearColor({background:[0.1,0.2,0.3],outputColorSpaceMode:1,toneMappingMode:3});
            out.linear=backgroundClearColor({background:[0.1,0.2,0.3],outputColorSpaceMode:0});
            out.dark=backgroundClearColor({background:[0.002,0,1],outputColorSpaceMode:1});
            console.log(JSON.stringify(out));""")
        if r !== nothing
            # three.js r186 in headless Chromium clears Color(0.1,0.2,0.3) to (89,124,149)
            # under SRGBColorSpace, as render! + output_pass(:srgb) does; before the fix the
            # export showed the raw (26,51,77). ACES tone mapping does not touch it.
            @test round.(Int, 255 .* r["srgb"]) == [89, 124, 149]
            @test r["srgb"] ≈ [linear_to_srgb(0.1), linear_to_srgb(0.2), linear_to_srgb(0.3)] atol=2e-4
            # LinearSRGBColorSpace output keeps the working-space values.
            @test r["linear"] == [0.1, 0.2, 0.3]
            # Below 0.0031308 LinearToSRGB is the linear segment 12.92 c.
            @test r["dark"][1] ≈ 0.002 * 12.92
            @test r["dark"][3] ≈ 1.0
        end
    end
end
