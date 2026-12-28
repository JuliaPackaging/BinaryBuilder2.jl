using Test, BinaryBuilder2, Logging
using BinaryBuilder2: default_gcc_version, default_build_spec_generator
using BinaryBuilder2.BinaryBuilderToolchains: get_jll, available_gcc_majors
using Pkg.Types: VersionSpec

majors(specs) = [parse(Int, string(s)) for s in specs]

@testset "default_gcc_version" begin
    full = collect(8:15)
    # Compatible majors come first, newest first, then the rest, oldest first.  Julia 1.6.0
    # bundles libstdc++ 6.0.26, which GCC 9.1 matches, but the newest GCC 9 ships 6.0.28.
    @test majors(default_gcc_version("1.6"; available=full)) == [8, 9, 10, 11, 12, 13, 14, 15]
    @test majors(default_gcc_version("1.7"; available=full)) == [11, 10, 9, 8, 12, 13, 14, 15]
    @test majors(default_gcc_version("1.10"; available=full)) == [12, 11, 10, 9, 8, 13, 14, 15]
    # Julia 1.10.1 moved to libstdc++ 6.0.32, which GCC 13 matches
    @test majors(default_gcc_version("~1.10.1"; available=full))[1] == 13
    @test majors(default_gcc_version("1.11"; available=full))[1] == 13
    @test majors(default_gcc_version("1.12"; available=full))[1] == 14
    @test majors(default_gcc_version("1.13"; available=full))[1] == 15
    # The oldest admitted Julia decides
    @test majors(default_gcc_version("1.6 - 1.13"; available=full))[1] == 8
    # Julia versions newer than any recorded release bundle the newest recorded libstdc++
    @test majors(default_gcc_version("1.99"; available=full))[1] == 15

    # Without a compatible GCC, fall back to the oldest one, with a warning
    @test_logs (:warn, r"No available GCC ships a libstdc\+\+ as old as the one bundled with Julia 1.6.0") match_mode=:any begin
        @test majors(default_gcc_version("1.6"; available=[14, 15])) == [14, 15]
    end

    # With the GCC versions in `GCC_MAJOR_VERSIONS` (6, 7, 9 and 11 to 15): GCC 7 ships
    # libstdc++ 6.0.24, old enough for every Julia from 1.0 on; Julia 1.6.3 to 1.8.3 bundle
    # GCC 11's libstdc++, 1.8.4 to 1.10.0 GCC 12's, 1.10.1 GCC 13's, 1.12 GCC 14's and 1.13 GCC 15's.
    @test available_gcc_majors() == [6, 7, 9, 11, 12, 13, 14, 15]
    @test majors(default_gcc_version("1.6")) == [7, 6, 9, 11, 12, 13, 14, 15]
    @test majors(default_gcc_version("1.6.3")) == [11, 9, 7, 6, 12, 13, 14, 15]
    @test majors(default_gcc_version("1.7")) == [11, 9, 7, 6, 12, 13, 14, 15]
    @test majors(default_gcc_version("1.10")) == [12, 11, 9, 7, 6, 13, 14, 15]
    @test majors(default_gcc_version("1.10.1")) == [13, 12, 11, 9, 7, 6, 14, 15]
    @test majors(default_gcc_version("1.12")) == [14, 13, 12, 11, 9, 7, 6, 15]
    @test majors(default_gcc_version("1.13")) == [15, 14, 13, 12, 11, 9, 7, 6]
end

@testset "build_tarballs gcc_version" begin
    # The `GCC_jll` major version of each `CToolchain` of a dry-run build, by target spec name
    function gcc_majors(; kwargs...)
        meta = BuildMeta(; dry_run=["build"])
        with_logger(NullLogger()) do
            build_tarballs(;
                meta,
                src_name = "GCCVersionTest",
                src_version = v"1.0.0",
                sources = [],
                script = "true",
                platforms = [Platform("x86_64", "linux")],
                kwargs...,
            )
        end
        config = only(keys(meta.builds))
        return Dict(spec.name => only(get_jll(tc, "GCC_jll").package.version.major
                                      for tc in spec.toolchains if isa(tc, CToolchain))
                    for spec in config.target_specs)
    end

    # The default follows `julia_compat`, for host and target alike
    @test gcc_majors() == Dict("host" => 7, "target" => 7)
    @test gcc_majors(; julia_compat="1.7") == Dict("host" => 11, "target" => 11)
    @test gcc_majors(; julia_compat="1.12") == Dict("host" => 14, "target" => 14)
    @test gcc_majors(; julia_compat="1.13") == Dict("host" => 15, "target" => 15)
    # `gcc_version` overrides it...
    @test gcc_majors(; gcc_version=14) == Dict("host" => 14, "target" => 14)
    @test gcc_majors(; gcc_version="6", julia_compat="1.12") == Dict("host" => 6, "target" => 6)
    @test gcc_majors(; gcc_version=15) == Dict("host" => 15, "target" => 15)
    # ... and a `CToolchain`'s own `gcc_version` overrides that
    @test gcc_majors(; gcc_version=14, target_toolchains=[CToolchain(; gcc_version=6)]) ==
          Dict("host" => 14, "target" => 6)
    @test_throws ArgumentError gcc_majors(; gcc_version=v"14.2")

    # A custom `build_spec_generator` makes its own toolchains
    custom = default_build_spec_generator(; target_toolchains=[CToolchain()], host_toolchains=[CToolchain()])
    @test_throws r"`gcc_version` applies only to the default `build_spec_generator`" gcc_majors(; gcc_version=6, build_spec_generator=custom)
end
