using Test, BinaryBuilderToolchains, Base.BinaryPlatforms, Pkg
using BinaryBuilderToolchains: gcc_libstdcxx_version, available_gcc_majors, gcc_versionspec,
                               gcc_version_candidates, select_gcc_family, get_jll,
                               GCC_FAMILY_JLLS, GCC_JLL_UUID, GCC_MAJOR_VERSIONS
using BinaryBuilderSources: resolution_platform
using Pkg.Types: VersionSpec

@testset "gcc_libstdcxx_version" begin
    @test gcc_libstdcxx_version(6) == v"6.0.22"
    @test gcc_libstdcxx_version(7) == v"6.0.24"
    # The newest release of a series counts: GCC 9.1 ships 6.0.26, but 9.5 ships 6.0.28
    @test gcc_libstdcxx_version(9) == v"6.0.28"
    @test gcc_libstdcxx_version(11) == v"6.0.29"
    @test gcc_libstdcxx_version(12) == v"6.0.30"
    @test gcc_libstdcxx_version(13) == v"6.0.32"
    @test gcc_libstdcxx_version(14) == v"6.0.33"
    @test gcc_libstdcxx_version(99) === nothing
    # Every available major version is in the table
    @test all(m -> gcc_libstdcxx_version(m) !== nothing, available_gcc_majors())
end

@testset "gcc_versionspec" begin
    @test gcc_versionspec(VersionSpec("14")) == VersionSpec("14")
    @test gcc_versionspec("6") == VersionSpec("6")
    @test gcc_versionspec(6) == VersionSpec("6")
    @test gcc_versionspec(v"14") == VersionSpec("14")
    @test_throws ArgumentError gcc_versionspec(v"14.2")
    @test_throws ArgumentError gcc_versionspec(:fourteen)

    @test gcc_version_candidates(nothing) == [VersionSpec(string(m)) for m in reverse(available_gcc_majors())]
    @test gcc_version_candidates(6) == [VersionSpec("6")]
    @test gcc_version_candidates([6, "14"]) == [VersionSpec("6"), VersionSpec("14")]
    @test_throws ArgumentError gcc_version_candidates([])
end

@testset "select_gcc_family" begin
    linux = Platform("x86_64", "linux")
    riscv64 = Platform("riscv64", "linux")
    @test available_gcc_majors(riscv64) == filter(!=(6), available_gcc_majors())
    @test available_gcc_majors(Platform("x86_64", "linux"; sanitize="memory_retval")) == [14, 15]
    @test available_gcc_majors(Platform("x86_64", "linux"; sanitize="memory_retval_origins")) == [14, 15]

    # GCC 11 and later support Apple Silicon
    @test available_gcc_majors(Platform("aarch64", "macos")) == [11, 12, 13, 14, 15]

    @test select_gcc_family(nothing, linux) == VersionSpec(string(maximum(available_gcc_majors())))
    @test select_gcc_family(6, linux) == VersionSpec("6")
    @test select_gcc_family(VersionSpec("14.4"), linux) == VersionSpec("14.4")
    # A range narrows to its newest available major version
    @test select_gcc_family(VersionSpec("6 - 7"), linux) == VersionSpec("7")
    @test_throws "has no build for aarch64-apple-darwin" select_gcc_family(VersionSpec("6 - 7"), Platform("aarch64", "macos"))
    @test_throws "GCC 8 is not available" select_gcc_family(8, linux)
    @test_throws "GCC 6 has no build for riscv64-linux-gnu" select_gcc_family(6, riscv64)
    # A list of preferences falls back, with a warning
    spec = @test_logs (:warn, r"Preferred GCC version unavailable for riscv64") select_gcc_family([6, 14], riscv64)
    @test spec == VersionSpec("14")
end

@testset "CToolchain gcc_version" begin
    host = BBHostPlatform()
    family_versions(tc) = Dict(name => get_jll(tc, name).package.version
                               for name in GCC_FAMILY_JLLS if get_jll(tc, name) !== nothing)
    linux = CrossPlatform(host => Platform("x86_64", "linux"))

    # Every GCC family JLL follows `gcc_version`
    for (gcc_version, major) in ((6, 6), ("7", 7), (9, 9), (11, 11), (12, 12), (13, 13), (v"14", 14), (VersionSpec("14"), 14), (15, 15))
        tc = CToolchain(linux; vendor=:gcc, gcc_version)
        versions = family_versions(tc)
        @test sort(collect(keys(versions))) == sort(collect(GCC_FAMILY_JLLS))
        @test all(v.major == major for v in values(versions))
        @test tc.binutils_toolchain.gcc_version.major == major
    end

    # The default is the newest available GCC
    newest = maximum(available_gcc_majors())
    @test get_jll(CToolchain(linux; vendor=:gcc), "GCC_jll").package.version.major == newest

    # The wrappers depend on the GCC version, so the cache key does too
    @test CToolchain(linux; vendor=:gcc, gcc_version=6).cache_key != CToolchain(linux; vendor=:gcc, gcc_version=14).cache_key

    # clang uses the GCC family for libstdc++ and libgcc
    tc = CToolchain(linux; vendor=:clang, cxx_runtime=:libstdcxx, gcc_version=6)
    @test get_jll(tc, "GCC_jll") === nothing
    @test all(v.major == 6 for v in values(family_versions(tc)))
    # ... but with libc++ and compiler-rt it gets only GCC's `libgcc_s`, from the newest
    # `GCC_support_libraries_jll`, whatever `gcc_version` is
    tc = CToolchain(linux; vendor=:clang, cxx_runtime=:libcxx, compiler_runtime=:compiler_rt, gcc_version=8)
    @test collect(keys(family_versions(tc))) == ["GCC_support_libraries_jll"]
    # The bootstrap compiler doesn't use the GCC family either
    if bootstrap_vendors_available()
        @test CToolchain(linux; vendor=:gcc_bootstrap, gcc_version=8).binutils_toolchain.gcc_version.major == 14
    end

    @test_throws "GCC 8 is not available" CToolchain(linux; vendor=:gcc, gcc_version=8)
    @test_throws "has no build for riscv64-linux-gnu" CToolchain(CrossPlatform(host => Platform("riscv64", "linux")); vendor=:gcc, gcc_version=6)
    # GCC 15 for riscv64 needs binutils 2.47
    riscv64 = CrossPlatform(host => Platform("riscv64", "linux"))
    @test CToolchain(riscv64; vendor=:gcc, gcc_version=15) isa CToolchain
    @test_throws "needs `binutils_version` v2.47.1 or later" CToolchain(riscv64; vendor=:gcc, gcc_version=15, binutils_version=v"2.41.1")
    @test CToolchain(riscv64; vendor=:gcc, gcc_version=14, binutils_version=v"2.41.1") isa CToolchain
    @test FortranToolchain(riscv64; gfortran_version=15) isa FortranToolchain
    @test_throws "needs `binutils_version` v2.47.1 or later" FortranToolchain(riscv64; gfortran_version=15, binutils_version=v"2.41.1")
end

# `GCC_MAJOR_VERSIONS` is maintained by hand; check it against General.
@testset "GCC_MAJOR_VERSIONS matches General" begin
    registries = Pkg.Registry.reachable_registries()
    function registry_info(uuid)
        reg = only(filter(r -> haskey(r, uuid), registries))
        # Julia 1.13 added the registry argument
        if applicable(Pkg.Registry.registry_info, reg, reg[uuid])
            return Pkg.Registry.registry_info(reg, reg[uuid])
        end
        return Pkg.Registry.registry_info(reg[uuid])
    end

    # Every registered `GCC_jll` major version is listed
    registered = sort(unique(v.major for (v, info) in registry_info(GCC_JLL_UUID).version_info if !info.yanked))
    @test registered == available_gcc_majors()

    # The `Artifacts.toml` of each JLL release, downloaded from the package server
    artifacts_tomls = Dict{Tuple{Base.UUID,Base.SHA1},String}()
    function artifacts_toml(pkg)
        tree_hash = registry_info(pkg.uuid).version_info[pkg.version].git_tree_sha1
        return get!(artifacts_tomls, (pkg.uuid, tree_hash)) do
            dir = mktempdir()
            Pkg.PlatformEngines.download_verify_unpack("$(Pkg.pkg_server())/package/$(pkg.uuid)/$(tree_hash)",
                                                      nothing, dir; ignore_existence=true, quiet_download=true)
            return joinpath(dir, "Artifacts.toml")
        end
    end

    # Whether the resolved release of `jll` has an artifact for its platform
    has_artifact(jll) = Pkg.Artifacts.artifact_meta(jll.package.name[1:end-4], artifacts_toml(jll.package);
                                                    platform=resolution_platform(jll)) !== nothing

    # Every target that a major version claims has builds of all the family JLLs
    host = BBHostPlatform()
    for major in available_gcc_majors(), target in supported_platforms(CToolchain)
        (_, supports) = only(filter(((m, _),) -> m == major, GCC_MAJOR_VERSIONS))
        supports(target) || continue
        tc = CToolchain(CrossPlatform(host => target); vendor=:gcc, gcc_version=major, use_ccache=false)
        @testset "GCC $(major) $(triplet(target))" begin
            for name in GCC_FAMILY_JLLS
                @test has_artifact(get_jll(tc, name))
            end
        end
    end
end
