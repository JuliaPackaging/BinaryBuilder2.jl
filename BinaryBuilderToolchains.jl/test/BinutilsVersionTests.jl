using Test, BinaryBuilderToolchains, Base.BinaryPlatforms
using BinaryBuilderToolchains: get_jll, default_binutils_version

@testset "binutils_version" begin
    host = BBHostPlatform()
    binutils_jll_version(tc) = get_jll(tc.deps, "Binutils_jll").package.version
    for target in (Platform("x86_64", "linux"), Platform("x86_64", "windows"), Platform("x86_64", "freebsd"))
        cp = CrossPlatform(host => target)
        @test binutils_jll_version(BinutilsToolchain(cp, :gcc)) == default_binutils_version
        @test binutils_jll_version(BinutilsToolchain(cp, :gcc; binutils_version=v"2.41.1")) == v"2.41.1"
    end

    # `CToolchain` passes `binutils_version` on to its `BinutilsToolchain`
    linux = CrossPlatform(host => Platform("x86_64", "linux"))
    @test binutils_jll_version(CToolchain(linux; vendor=:gcc).binutils_toolchain) == default_binutils_version
    @test binutils_jll_version(CToolchain(linux; vendor=:gcc, binutils_version=v"2.41.1").binutils_toolchain) == v"2.41.1"

    # macOS uses cctools, so `binutils_version` doesn't matter there
    macos = CrossPlatform(host => Platform("aarch64", "macos"))
    @test get_jll(BinutilsToolchain(macos, :clang; binutils_version=v"2.41.1").deps, "Binutils_jll") === nothing
end
