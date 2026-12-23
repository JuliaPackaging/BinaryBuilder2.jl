using BinaryBuilderPlatformExtensions, BinaryBuilderProducts

# Standalone archives have no dynamic sibling from which to inherit dependencies.
const zlib = StaticLibraryProduct("libz"; varname=:libz, deps=[], system_deps=[])
const libpng = StaticLibraryProduct("libpng16"; varname=:libpng,
    deps=[LibraryDependency(:Zlib_jll, :libz)], system_deps=["m", "setjmp"])

function build_archive(platform, product, source, prefix, options)
    build = prefix * "-build"
    run(`cmake -S $source -B $build -DCMAKE_INSTALL_PREFIX=$prefix
         -DCMAKE_TOOLCHAIN_FILE=$(ENV["CMAKE_TARGET_TOOLCHAIN"])
         -DCMAKE_BUILD_TYPE=Release -DCMAKE_INSTALL_LIBDIR=lib $options`)
    run(`cmake --build $build --parallel 4`)
    run(`cmake --install $build`)
    path = locate(product, prefix; platform, env=Dict("prefix" => prefix))
    isnothing(path) && error("Missing static product $(product.varname)")
    return joinpath(prefix, path)
end

function build_pair(platform, zsrc, pngsrc, out)
    target = gcc_target_triplet(platform)
    ispath(out) && !isempty(readdir(out)) && error("Use a fresh output directory for $target")
    z = joinpath(out, "z")
    png = joinpath(out, "png")
    ztime = @elapsed z_archive = build_archive(platform, zlib, zsrc, z, [
        "-DUNIX=ON", "-DZLIB_BUILD_TESTING=OFF", "-DZLIB_BUILD_SHARED=OFF", "-DZLIB_BUILD_STATIC=ON",
    ])
    pngtime = @elapsed png_archive = build_archive(platform, libpng, pngsrc, png, [
        "-DUNIX=ON",
        "-DPNG_SHARED=OFF", "-DPNG_STATIC=ON", "-DPNG_TESTS=OFF", "-DPNG_TOOLS=OFF",
        "-DZLIB_LIBRARY=$z_archive", "-DZLIB_INCLUDE_DIR=$z/include",
    ])
    @info target ztime pngtime z_archive png_archive
    probe = joinpath(@__DIR__, "roundtrip.c")
    libs = ["-l$lib" for lib in libpng.system_deps]
    run(`$(ENV["CC"]) --target=$target -DBITS=$(nbits(platform)) -I$png/include -I$z/include
         $probe $png_archive $z_archive $libs -o $out/roundtrip.wasm`)
end

if abspath(PROGRAM_FILE) == @__FILE__
    length(ARGS) == 4 || error("usage: recipes.jl TARGET ZLIB_SOURCE LIBPNG_SOURCE OUTPUT")
    platforms = wasi_platforms(; wasm_eh="standard", wasm_features="base1", wasi_libc="jl1")
    target = ARGS[1]
    matches = filter(p -> gcc_target_triplet(p) == target, platforms)
    isempty(matches) && error("Expected wasm32-wasip1 or wasm64-wasip1, got $target")
    platform = only(matches)
    build_pair(platform, abspath.(ARGS[2:end])...)
end
