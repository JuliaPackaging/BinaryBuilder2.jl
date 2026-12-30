# Included by `runtests.jl` into a module that has already loaded `common.jl`.

using BinaryBuilderToolchains: gfortran_versionspec, get_jll, gcc_runtime_libdir, clang_libdir
using Pkg.Types: VersionSpec

# The GCC family JLLs that a `FortranToolchain` installs, all at one `major.minor`
const gfortran_family = ("GFortran_jll", "GCC_link_tools_jll", "LibGFortran_jll", "GCC_support_libraries_jll", "GCC_crt_objects_jll")

# The directory our `libgfortran` gets deployed to, so that native test programs can load it
gfortran_libdir(prefix, target) = joinpath(prefix, "gfortran", gcc_runtime_libdir(target))

@testset "FortranToolchain" begin
    host = BBHostPlatform()
    # `HostPlatform()` is tagged with Julia's `libgfortran_version`, which would pin GFortran
    native = CrossPlatform(host => host)

    @testset "version selection" begin
        linux = Platform("x86_64", "linux")
        @test gfortran_versionspec(linux, nothing) == VersionSpec("*")
        @test gfortran_versionspec(Platform("x86_64", "linux"; libgfortran_version=v"3"), nothing) == VersionSpec("6")
        @test gfortran_versionspec(Platform("x86_64", "linux"; libgfortran_version=v"4"), nothing) == VersionSpec("7")
        @test gfortran_versionspec(Platform("x86_64", "linux"; libgfortran_version=v"5"), nothing) == VersionSpec("8-*")
        @test gfortran_versionspec(linux, "7") == VersionSpec("7")
        @test gfortran_versionspec(linux, 14) == VersionSpec("14")
        @test gfortran_versionspec(Platform("x86_64", "linux"; libgfortran_version=v"5"), VersionSpec("14")) == VersionSpec("14")
        @test_throws ArgumentError gfortran_versionspec(Platform("x86_64", "linux"; libgfortran_version=v"3"), "14")
        @test_throws ArgumentError gfortran_versionspec(Platform("x86_64", "linux"; libgfortran_version=v"5"), "7")
        @test_throws ArgumentError FortranToolchain(CrossPlatform(host => Platform("x86_64", "linux"; sanitize="memory_retval")))
    end

    @testset "JLLs and environment" begin
        for (tag, major) in ((v"3", 6), (v"4", 7), (v"5", 15))
            target = Platform(arch(host), "linux"; libgfortran_version=tag)
            ft = FortranToolchain(CrossPlatform(host => target))
            @test ft.gfortran_version.major == major
            for name in gfortran_family
                jll = get_jll(ft.deps, name)
                @test jll !== nothing
                @test (jll.package.version.major, jll.package.version.minor) ==
                      (ft.gfortran_version.major, ft.gfortran_version.minor)
            end
            # The JLLs are installed apart from `CToolchain`'s `gcc/`; of the rest of GCC,
            # only `GCC_link_tools_jll` is needed, and there's no C++ runtime
            @test all(startswith(jll.target, "gfortran") for jll in ft.deps)
            @test get_jll(ft.deps, "GCC_jll") === nothing
            @test get_jll(ft.deps, "LibStdCxx_jll") === nothing
        end

        ft6 = FortranToolchain(native; gfortran_version="6")
        ft14 = FortranToolchain(native; gfortran_version="14")
        @test BinaryBuilderToolchains.cache_key(ft6) != BinaryBuilderToolchains.cache_key(ft14)

        env = toolchain_env(FortranToolchain(native; env_prefixes=["", "TARGET_"]), "/opt/toolchain")
        gfortran = "$(triplet(gcc_platform(host)))-gfortran"
        for var in ("FC", "F77", "F90", "TARGET_FC")
            @test env[var] == gfortran
        end
        @test startswith(env["PATH"], "/opt/toolchain/wrappers")
    end

    # Build and run the test suite natively, with the C compiler of a GCC or Clang
    # `CToolchain` and each GFortran: the C and Fortran compilers' versions need not match,
    # and the C compiler links `-lgfortran` through the symlinks in its library directories.
    @testset "native testsuite (GFortran $(v), $(vendor))" for v in ("6", "7", "9", "11", "12", "13", "14", "15"), vendor in (:gcc, :clang)
        ft = FortranToolchain(native; gfortran_version=v)
        with_toolchains([CToolchain(native; vendor, use_ccache=false), ft, htt_toolchain]) do prefix, env
            # The symlinks resolve to this GFortran's `libgfortran`
            n = BinaryBuilderToolchains.libgfortran_major(ft.gfortran_version)
            for libdir in (joinpath("gcc", gcc_runtime_libdir(host)), clang_libdir(host))
                libgfortran_so = joinpath(prefix, libdir, "libgfortran.so")
                @test islink(libgfortran_so)
                @test realpath(libgfortran_so) == realpath(joinpath(gfortran_libdir(prefix, host), "libgfortran.so"))
                @test isfile(joinpath(prefix, libdir, "libgfortran.so.$(n)"))
            end
            env = copy(env)
            env["LD_LIBRARY_PATH"] = join(filter(!isempty, [gfortran_libdir(prefix, host), get(env, "LD_LIBRARY_PATH", "")]), ":")
            p, output = capture_output(setenv(`$(env["FC"]) --version`, env))
            @test success(p)
            # JLL patch releases may repackage a GFortran release, so compare `major.minor`
            @test occursin(" $(ft.gfortran_version.major).$(ft.gfortran_version.minor).", output)
            toolchain_tests(prefix, env, native, "FortranToolchain")
        end
    end
end
