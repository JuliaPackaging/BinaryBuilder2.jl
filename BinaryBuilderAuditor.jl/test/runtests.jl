using Test, BinaryBuilderProducts, BinaryBuilderAuditor, JLLGenerator, BinaryBuilderToolchains, TreeArchival

include("ScanningTests.jl")
include("AuditConfigTests.jl")
include("SystemLibrariesTests.jl")
include("passes/RelativeSymlinkTests.jl")
include("passes/DanglingSymlinkTests.jl")
include("passes/PkgConfigTests.jl")
include("passes/LibtoolArchivesTests.jl")
include("passes/LicenseTests.jl")
include("passes/LibrarySONAMETests.jl")
include("passes/DynamicLinkageTests.jl")
include("passes/CodeSigningTests.jl")
include("passes/StaticLibrariesTests.jl")
include("JuliaLibstdcxxTests.jl")
include("passes/RuntimeRequirementsTests.jl")
include("passes/PackageChecksTests.jl")
include("passes/FrameworkTests.jl")
include("passes/StaticLinkingTests.jl")

@testset "audit!" begin
    platform = CrossPlatform(BBHostPlatform() => HostPlatform())
    toolchain = CToolchain(platform; use_ccache=false)

    # Use some bundled C source code from our test suite
    libplus_c_path = joinpath(@__DIR__, "source", "libplus.c")
    libmult_c_path = joinpath(@__DIR__, "source", "libmult.c")

    libplus_soname = versioned_shlib("libplus", 1, platform)
    libmult_soname = versioned_shlib("libmult", 2, platform)

    # We will create a library without an SONAME by using the BB toolchain package
    mktempdir() do prefix
        # Compile the C source code into a shared library that has no SONAME.
        mkpath(joinpath(prefix, "lib"))
        libplus_path = joinpath(prefix, "lib", libplus_soname)
        libmult_path = joinpath(prefix, "lib", libmult_soname)
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path)`, env))
            symlink(joinpath(prefix, "lib", libplus_soname), joinpath(prefix, "lib", "libplus$(dlext(platform))"))
            run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib -lplus`, env))
            mkpath(joinpath(prefix, "share", "licenses", "libplus"))
            touch(joinpath(prefix, "share", "licenses", "libplus", "LICENSE.md"))
        end

        library_products = [
            LibraryProduct("libplus", :libplus),
            LibraryProduct("libmult", :libmult),
        ]
        no_deps = AuditInfo()
        result = audit!(prefix, library_products, no_deps; verbose=true)
        @test readlink(joinpath(prefix, "lib", "libplus$(dlext(platform))")) == libplus_soname
        @test length(result.jll_lib_products) == 2
        @test success(result)

        # A library shipped both ways is described once per linkage
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -c -o $(joinpath(prefix, "lib", "libplus.o")) $(libplus_c_path)`, env))
            run(setenv(`$(get(env, "AR", "ar")) rcs $(joinpath(prefix, "lib", "libplus.a")) $(joinpath(prefix, "lib", "libplus.o"))`, env))
            rm(joinpath(prefix, "lib", "libplus.o"))
        end
        both_ways = [
            LibraryProduct("libplus", :libplus; static = StaticLibraryProduct("libplus")),
            LibraryProduct("libmult", :libmult),
        ]
        result = audit!(prefix, both_ways, no_deps; readonly=true)
        @test success(result)
        @test length(result.jll_lib_products) == 3
        libplus_a = only(p for p in result.jll_lib_products if isa(p, JLLStaticLibraryProduct))
        @test libplus_a.varname == :libplus && libplus_a.path == "lib/libplus.a"
        @test libplus_a.system_deps == only(p for p in result.jll_lib_products if isa(p, JLLLibraryProduct) && p.varname == :libplus).system_deps
        rm(joinpath(prefix, "lib", "libplus.a"))

        # Run audit a second time with `readonly=true`, ensure that the treehash does not change
        pre_treehash = treehash(prefix)
        result = audit!(prefix, library_products, no_deps; readonly=true)
        post_treehash = treehash(prefix)
        @test pre_treehash == post_treehash
        @test length(result.jll_lib_products) == 2
        @test success(result)

        # Also check to see that this works if we say that `libplus` belongs
        # to another JLL/extraction:
        info = AuditInfo(Dict(
            :LibPlus_jll => AuditDependencyInfo([
                JLLLibraryProduct(
                    :libplus,
                    joinpath("lib", libplus_soname),
                    [], [],
                ),
            ]),
        ))
        result = audit!(prefix, [LibraryProduct("libmult", :libmult)], info; readonly=true)
        post_treehash = treehash(prefix)
        @test pre_treehash == post_treehash
        @test length(result.jll_lib_products) == 1
        @test success(result)
    end
end
