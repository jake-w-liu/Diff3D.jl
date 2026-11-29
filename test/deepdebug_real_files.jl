using Test, Diff3D

# Defects found by loading real exporters' files (the three.js r186 example
# assets) with Diff3D and three.js side by side. Each test rebuilds the cause
# in a tiny hand-made file.

@testset "TGA written short before its footer loads as in three.js" begin
    # The windmill_2 textures of the three.js manual hold a few hundred bytes
    # fewer than their 2048x2048 24-bit pixels need, followed by a complete
    # TGA 2.0 footer. TGALoader.js tgaParse takes the short subarray (footer
    # included) and reads the missing bytes as 0; Diff3D raised "pixel data is
    # truncated".
    header(w, h, bits; flags=0x00) = UInt8[0, 0, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, w, 0, h, 0, bits, flags]
    footer = vcat(zeros(UInt8, 8), Vector{UInt8}("TRUEVISION-XFILE.\0"))
    path = tempname() * ".tga"
    # 4x2 32-bit top-left image: 32 pixel bytes, of which the file has 2 + the
    # 26 footer bytes; the last 4 are missing.
    write(path, vcat(header(4, 2, 32; flags=0x20), UInt8[1, 2], footer))
    img = load_tga(path)
    stream = vcat(UInt8[1, 2], footer, zeros(UInt8, 4))
    for y in 1:2, x in 1:4
        p = ((y - 1) * 4 + (x - 1)) * 4
        @test img[y, x, :] == [stream[p + 3], stream[p + 2], stream[p + 1], stream[p + 4]] ./ 255
    end
    @test img[2, 4, :] == [0, 0, 0, 0]
    # 24-bit pixels keep alpha 1 where their colour bytes are missing.
    write(path, vcat(header(4, 3, 24), UInt8[5, 6, 7], footer))
    img = load_tga(path)
    @test img[3, 1, :] == [7, 6, 5, 255] ./ 255          # bottom-left origin
    @test img[1, 4, :] == [0, 0, 0, 1]
    # Without the footer the file was cut off after writing: still an error.
    write(path, vcat(header(4, 3, 24), UInt8[5, 6, 7], zeros(UInt8, 26)))
    @test_throws ArgumentError load_tga(path)
    # A file holding less than half of the pixel data it declares is an error,
    # so a tiny file cannot ask for a huge image.
    write(path, vcat(header(255, 255, 24), zeros(UInt8, 100), footer))
    @test_throws ArgumentError load_tga(path)
    # Short colour-mapped images keep raising: three.js makes a pixel with no
    # index black, which a zero index would not reproduce.
    indexed = UInt8[0, 1, 1, 0, 0, 2, 0, 24, 0, 0, 0, 0, 8, 0, 8, 0, 8, 0x20]
    write(path, vcat(indexed, zeros(UInt8, 6), UInt8[0, 1, 0, 1, 0, 1], footer))
    @test_throws ArgumentError load_tga(path)
    rm(path)
end
