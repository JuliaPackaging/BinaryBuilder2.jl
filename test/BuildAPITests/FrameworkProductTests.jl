using Test, BinaryBuilder2, Random, TOML, Artifacts
using BinaryBuilder2: get_package_result, collect_extractions, jll_dir, in_universe
using JLLGenerator: JLLLibraryDep
import BinaryBuilderAuditor

if !isdefined(@__MODULE__, :TestingUtils)
    include(joinpath(pkgdir(BinaryBuilder2), "test", "TestingUtils.jl"))
end
include(joinpath(pkgdir(BinaryBuilderAuditor), "test", "CodeSignatureUtils.jl"))

@testset "Framework bundles" begin
    universe_name = "framework-tests-$(randstring(4))"
    meta = BuildMeta(; universe_name)
    run_build_tarballs(meta, joinpath(@__DIR__, "build_examples", "framework_product.jl"))
    package_result = get_package_result(meta, "FrameworkExample")
    @test package_result.status == :success

    extractions = Dict(triplet(er.config.platform) => er for er in collect_extractions(package_result))
    @test length(extractions) == 3
    for (target, er) in extractions
        @test er.status ∈ (:success, :cached)
        jlps = Dict(p.varname => p for p in er.jll_lib_products)
        if occursin("apple", target)
            # On macOS the products are the binaries inside the framework bundles
            @test jlps[:libplus].path == "lib/Plus.framework/Versions/A/Plus"
            @test jlps[:libplus].soname == "@rpath/Plus.framework/Versions/A/Plus"
            @test jlps[:libmult].path == "lib/Mult.framework/Versions/A/Mult"
            @test jlps[:libmult].soname == "@rpath/Mult.framework/Versions/A/Mult"

            # The bundle layout survives packaging
            fw = joinpath(artifact_path(er), "lib", "Mult.framework")
            @test readlink(joinpath(fw, "Versions", "Current")) == "A"
            @test readlink(joinpath(fw, "Mult")) == "Versions/Current/Mult"
            @test isfile(joinpath(fw, "Mult"))

            # The auditor rewrote the install names, then re-signed the binaries
            for name in ("Plus", "Mult")
                @test codesignature_status(joinpath(artifact_path(er), "lib", "$(name).framework", "Versions", "A", name)) == :adhoc
            end
        else
            # Elsewhere they are plain shared libraries
            @test jlps[:libplus].path == "lib/libPlus.so"
            @test jlps[:libmult].path == "lib/libMult.so"
        end
        @test jlps[:libmult].deps == [JLLLibraryDep(nothing, :libplus)]
    end

    # Each platform's JLL.toml entry records the framework binary as a library
    jll_toml = TOML.parsefile(joinpath(jll_dir(package_result), "JLL.toml"))
    for build in jll_toml["builds"]
        products = Dict(p["name"] => p for p in build["products"])
        @test all(p["type"] == "library" for p in values(products))
        if occursin("apple", build["platform"])
            @test products["libmult"]["path"] == "lib/Mult.framework/Versions/A/Mult"
        end
    end

    # DEBUG (aarch64 CI): what's in each extraction's artifact and the JLL's Artifacts.toml
    for er in collect_extractions(package_result)
        ap = artifact_path(er)
        println(stderr, "DEBUG extraction ", triplet(er.config.platform), " status=", er.status, " artifact=", er.artifact, " path=", ap)
        run(pipeline(ignorestatus(`find $(ap) -exec file '{}' +`); stdout=stderr))
    end
    println(stderr, "DEBUG Artifacts.toml:\n", read(joinpath(jll_dir(package_result), "Artifacts.toml"), String))
    println(stderr, "DEBUG HostPlatform: ", triplet(HostPlatform()))
    println(stderr, "DEBUG JLL.toml:\n", read(joinpath(jll_dir(package_result), "JLL.toml"), String))
    run(pipeline(ignorestatus(`find $(jll_dir(package_result)) -not -path '*/.git/*' -type f`); stdout=stderr))
    for (root, _, files) in walkdir(joinpath(jll_dir(package_result), "src"))
        for f in files
            println(stderr, "DEBUG file ", joinpath(root, f), ":\n", read(joinpath(root, f), String))
        end
    end
    run(pipeline(ignorestatus(`uname -a`); stdout=stderr))

    # The JLL loads on this (Linux) host, through the plain library paths
    in_universe(meta.universe) do env
        mktempdir() do project
            code = """
            using Pkg, Test
            Pkg.develop(; path=$(repr(jll_dir(package_result))), io=devnull)
            using FrameworkExample_jll
            println(stderr, "DEBUG pathof = ", pathof(FrameworkExample_jll))
            println(stderr, "DEBUG origin = ", get(Base.pkgorigins, Base.PkgId(FrameworkExample_jll), nothing))
            println(stderr, "DEBUG DEPOT_PATH = ", DEPOT_PATH, " LOAD_PATH = ", LOAD_PATH, " active = ", Base.active_project())
            println(stderr, "DEBUG caches = ", Base.find_all_in_cache_path(Base.PkgId(FrameworkExample_jll)))
            println(stderr, "DEBUG loaded JLL.toml treehashes: ", filter(l -> occursin("treehash", l), readlines(joinpath(pkgdir(FrameworkExample_jll), "JLL.toml"))))
            println(stderr, "DEBUG LazyJLLWrappers ", pkgversion(FrameworkExample_jll.LazyJLLWrappers), " at ", pathof(FrameworkExample_jll.LazyJLLWrappers), " platform = ", FrameworkExample_jll.platform)
            println(stderr, "DEBUG artifact_dir = ", FrameworkExample_jll.artifact_dir, " libplus_path = ", FrameworkExample_jll.libplus_path)
            run(pipeline(ignorestatus(`find \$(FrameworkExample_jll.artifact_dir) -exec file '{}' +`); stdout=stderr))
            @test FrameworkExample_jll.is_available()
            @test endswith(FrameworkExample_jll.libmult_path, "libMult.so")
            @test ccall((:mult, libmult), Cint, (Cint, Cint), 3, 4) == 12
            """
            @test success(run(addenv(`$(Base.julia_cmd()) --project=$(project) -e $(code)`, env)))
        end
    end
end
