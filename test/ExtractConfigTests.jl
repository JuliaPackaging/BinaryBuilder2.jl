using Test, BinaryBuilder2, SHA, MultiHashParsing
using BinaryBuilder2: extract_spec_hash, resolve_audit_config

@testset "extraction spec hash" begin
    build_hash = SHA1Hash(sha1("build"))
    h(products...) = extract_spec_hash(build_hash, "install libfoo", AbstractProduct[products...])

    # Products without an archive hash as they always have, so that existing cache
    # entries stay valid
    legacy = SHA1Hash(sha1(join([
        "[extraction_metadata]",
        "  build_hash = $(build_hash)",
        "  script_hash = $(SHA1Hash(sha1("install libfoo")))",
        "[products]",
        "  libfoo = [\"libfoo\"]",
        "",
    ], "\n")))
    @test h(LibraryProduct("libfoo", :libfoo)) == legacy

    # A library's archive counts, and so does what it declares
    lib(; kwargs...) = LibraryProduct("libfoo", :libfoo; static = StaticLibraryProduct("libfoo"; kwargs...))
    @test h(lib()) != legacy
    @test h(lib()) != h(lib(; deps = LibraryDependency[]))
    @test h(lib(; deps = [LibraryDependency(:libbar)])) != h(lib(; deps = [LibraryDependency(:Bar_jll, :libbar)]))
    @test h(lib()) != h(lib(; system_deps = ["m"]))

    # ... and a standalone archive's declarations count just the same
    standalone(; deps = LibraryDependency[], system_deps = String[]) =
        StaticLibraryProduct("libfoo"; varname = :libfoo_a, deps, system_deps)
    @test h(standalone()) == h(standalone())
    @test h(standalone()) != h(standalone(; deps = [LibraryDependency(:libbar)]))
    @test h(standalone()) != h(standalone(; system_deps = ["m"]))

    # Only a non-default audit config counts
    @test extract_spec_hash(build_hash, "install libfoo", AbstractProduct[LibraryProduct("libfoo", :libfoo)], AuditConfig()) == legacy
    no_rpaths = AuditConfig(; rpaths_consistent = false)
    @test extract_spec_hash(build_hash, "install libfoo", AbstractProduct[LibraryProduct("libfoo", :libfoo)], no_rpaths) != legacy
    extra_libs = AuditConfig(; extra_system_libraries = ["libcuda.so.1"])
    @test extract_spec_hash(build_hash, "install libfoo", AbstractProduct[LibraryProduct("libfoo", :libfoo)], extra_libs) != legacy
end

@testset "resolve_audit_config" begin
    no_rpaths = AuditConfig(; rpaths_consistent = false)
    linux = Platform("x86_64", "linux")
    cross = CrossPlatform(linux => Platform("aarch64", "linux"))
    @test resolve_audit_config(no_rpaths, linux) === no_rpaths
    per_platform = p -> isa(p, CrossPlatform) ? no_rpaths : AuditConfig()
    @test resolve_audit_config(per_platform, cross) == no_rpaths
    @test resolve_audit_config(per_platform, linux) == AuditConfig()
    @test_throws ArgumentError resolve_audit_config(p -> nothing, linux)
end

@testset "splitting components" begin
    using BinaryBuilder2: assign_components!, split_components!
    using JLLGenerator, Pkg
    using JLLGenerator: component_name

    # Only static archives are assigned a component
    products = AbstractJLLProduct[
        JLLLibraryProduct(:libfoo, "lib/libfoo.so", [], []),
        JLLStaticLibraryProduct(:libfoo, "lib/libfoo.a"; system_deps = ["c"]),
    ]
    unassigned = copy(products)
    assign_components!(products)
    @test products[1] == unassigned[1]
    @test products[2] == JLLStaticLibraryProduct(:libfoo, "lib/libfoo.a"; system_deps = ["c"], component = "static")
    # ... while the split follows whatever the records say
    push!(products, JLLStaticLibraryProduct(:libbar, "lib/libbar.a"; component = "extras"))
    @test component_name.(products) == [nothing, "static", "extras"]

    mktempdir() do artifacts_dir; mktempdir() do artifact_dir
        mkpath(joinpath(artifact_dir, "lib"))
        mkpath(joinpath(artifact_dir, "include"))
        write(joinpath(artifact_dir, "lib", "libfoo.a"), "archive")
        write(joinpath(artifact_dir, "lib", "libbar.a"), "another archive")
        symlink("libfoo.a", joinpath(artifact_dir, "lib", "libfoo_alias.a"))
        symlink("nowhere", joinpath(artifact_dir, "lib", "dangling"))
        write(joinpath(artifact_dir, "lib", "libfoo.so"), "shared")
        write(joinpath(artifact_dir, "include", "foo.h"), "header")

        components = Pkg.Artifacts.with_artifacts_directory(artifacts_dir) do
            split_components!(artifact_dir, products)
        end
        @test Set(keys(components)) == Set(["static", "extras"])
        lib(name) = joinpath(artifacts_dir, bytes2hex(components[name]), "lib")
        # Each archive moves to its own component, along with the symlinks to it...
        @test sort(readdir(lib("static"))) == ["libfoo.a", "libfoo_alias.a"]
        @test islink(joinpath(lib("static"), "libfoo_alias.a"))
        @test readdir(lib("extras")) == ["libbar.a"]
        # ... while everything else stays, headers included
        @test sort(readdir(joinpath(artifact_dir, "lib"))) == ["dangling", "libfoo.so"]
        @test isfile(joinpath(artifact_dir, "include", "foo.h"))

        # Nothing to split
        @test isempty(split_components!(artifact_dir, products[1:1]))
    end; end

    # A file belongs to exactly one artifact
    mktempdir() do artifacts_dir; mktempdir() do artifact_dir
        write(joinpath(artifact_dir, "libfoo.a"), "archive")
        symlink("libfoo.a", joinpath(artifact_dir, "libfoo_alias.a"))
        static = JLLStaticLibraryProduct(:libfoo, "libfoo.a"; component = "static")
        split(products...) = Pkg.Artifacts.with_artifacts_directory(artifacts_dir) do
            split_components!(artifact_dir, AbstractJLLProduct[products...])
        end
        for other in (
            JLLStaticLibraryProduct(:libbar, "libfoo.a"; component = "extras"),
            JLLStaticLibraryProduct(:libbar, "libfoo.a"),
            JLLFileProduct(:libfoo_a, "libfoo.a"),
            JLLFileProduct(:libfoo_a, "libfoo_alias.a"),
        )
            @test_throws "belong to" split(static, other)
            @test_throws "belong to" split(other, static)
        end
        # ... which must exist
        @test_throws "does not exist" split(static, JLLStaticLibraryProduct(:libbar, "libbar.a"; component = "static"))
        # ... and nothing moves if there is any problem
        @test sort(readdir(artifact_dir)) == ["libfoo.a", "libfoo_alias.a"]
        @test isempty(readdir(artifacts_dir))
    end; end
end
