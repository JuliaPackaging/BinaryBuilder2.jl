using Test, BinaryBuilder2, Pkg
using BinaryBuilder2: parse_build_tarballs_args
using Base.BinaryPlatforms

# Ensure that, when testing, we do not attempt to authenticate to GitHub
BinaryBuilder2.allow_github_authentication[] = false
@testset "BuildMeta" begin
    @testset "parse_build_tarballs_args" begin
        # Ensure that we get very simple defaults for no args
        parsed_kwargs = parse_build_tarballs_args(String[])
        @test !parsed_kwargs[:verbose]
        @test !parsed_kwargs[:require_cached]
        @test parsed_kwargs[:universe_name] === nothing
        @test parsed_kwargs[:deploy_org] === nothing
        @test parsed_kwargs[:register] === false
        @test !haskey(parsed_kwargs, :debug_modes)
        @test !haskey(parsed_kwargs, :register_depot)
        @test !haskey(parsed_kwargs, :target_list)
        @test !haskey(parsed_kwargs, :disabled_caches)

        # Next, turn on options that have defaults
        parsed_kwargs = parse_build_tarballs_args(String[
            "--verbose",
            "--debug",
            "--deploy",
            "--register",
        ])
        @test parsed_kwargs[:verbose]
        @test parsed_kwargs[:register] === true
        @test parsed_kwargs[:debug_modes] == Set(["build-error","extract-error"])
        @test parsed_kwargs[:deploy_org] === nothing
        @test !haskey(parsed_kwargs, :target_list)

        # Triplets carrying `target_*` tags become `CrossPlatform`s
        parsed_kwargs = parse_build_tarballs_args(String[
            "x86_64-linux-gnu-target_libc+glibc-target_os+linux-target_arch+aarch64,x86_64-linux-gnu",
        ])
        @test parsed_kwargs[:target_list] == [
            CrossPlatform(Platform("x86_64", "linux") => Platform("aarch64", "linux")),
            Platform("x86_64", "linux"),
        ]

        # Next, supply arguments to everything all
        parsed_kwargs = parse_build_tarballs_args(String[
            "--debug=build-start",
            "--deploy=JuliaBinaryWrappers",
            "--universe=the_verse",
            "--register=JuliaRegistries/General",
            "--disable-caches=all",
            "--require-cached",
            "x86_64-apple-darwin14,aarch64-linux-musl,i686-linux-gnu-libgfortran3-cxx11",
        ])
        @test parsed_kwargs[:debug_modes] == Set(["build-start"])
        @test parsed_kwargs[:require_cached]
        @test parsed_kwargs[:deploy_org] == "JuliaBinaryWrappers"
        @test parsed_kwargs[:universe_name] == "the_verse"
        @test parsed_kwargs[:register] == "JuliaRegistries/General"
        @test parsed_kwargs[:target_list] == [
            Platform("x86_64", "macos"; os_version=v"14"),
            Platform("aarch64", "linux"; libc="musl"),
            Platform("i686", "linux"; libgfortran_version=v"3", cxxstring_abi="cxx11"),
        ]
    end

    @testset "BuildMeta" begin
        # First, test default options
        meta = BuildMeta()
        @test isempty(meta.builds)
        @test isempty(meta.extractions)
        @test isempty(meta.packagings)
        @test isempty(meta.target_list)
        @test !meta.verbose
        @test isempty(meta.debug_modes)
        @test meta.universe.name === nothing
        @test !meta.universe.persistent
        @test meta.archive_dir === nothing
        @test isempty(meta.disabled_caches)
        @test !meta.require_cached
        @test isempty(meta.dry_run)
        @test !meta.register

        # Now, provide parameters for all sorts of stuff
        universe_name = "BB2_test_universe-$(time())"
        archive_dir_parent = mktempdir()
        meta = BuildMeta(;
            target_list=[
                Platform("x86_64", "linux"),
                Platform("i686", "windows"),
            ],
            verbose=true,
            archive_dir=joinpath(archive_dir_parent, "archive"),
            debug_modes=["build-stop"],
            dry_run=["all"],
            deploy_org="JuliaBinaryWrappers",
            universe_name,
            register=true,
        )
        @test isempty(meta.builds)
        @test isempty(meta.extractions)
        @test isempty(meta.packagings)
        @test length(meta.target_list) == 2
        @test os(meta.target_list[1]) == "linux"
        @test os(meta.target_list[2]) == "windows"
        @test meta.verbose
        @test isdir(meta.archive_dir)
        @test realpath(meta.archive_dir) == realpath(joinpath(archive_dir_parent, "archive"))
        @test meta.debug_modes == Set(["build-stop"])
        @test meta.dry_run == Set(["build", "extract", "package"])
        @test meta.register
        @test meta.universe.register_url == "https://github.com/JuliaBinaryWrappers/General"
        @test BinaryBuilder2.target_registry(meta.universe).name == "General"
        @test meta.universe.name == universe_name
        @test meta.universe.deploy_org == "JuliaBinaryWrappers"

        # Always try to clean up the universe, so we don't leak it.
        cleanup(meta.universe)

        # Next, test some errors
        @test_throws ArgumentError BuildMeta(;debug_modes=["foo"])
        @test_throws ArgumentError BuildMeta(;disabled_caches=["build"], require_cached=true)
        @test_throws ArgumentError BuildMeta(;register=true)
        @test_throws ArgumentError BuildMeta(;register="JuliaRegistries/General")
        @test_throws ArgumentError BuildMeta(;deploy_org="JuliaBinaryWrappers", register="JuliaRegistries/NotARegistry")
        @test_throws ArgumentError BuildMeta(;deploy_org="JuliaBinaryWrappers", register="https://github.com/JuliaRegistries/NotARegistry")
        @test_throws ArgumentError BuildMeta(;deploy_org="JuliaBinaryWrappers", register="https://example.com/General")

        # Next, test end-to-end parsing of ARGS-style options
        meta = BuildMeta([
            "--verbose",
            "--debug=start",
            "--deploy=JuliaBinaryWrappers",
            "--register=https://github.com/JuliaRegistries/General.git/",
            "--archive-dir=$(joinpath(archive_dir_parent, "archive"))",
            "--universe=$(universe_name)",
            "--disable-caches=build,jll",
            "--build-hashes=sha1:"*"0"^40,
            "--package-hashes=sha1:"*"1"^40,
            "x86_64-linux-gnu,x86_64-linux-musl,i686-linux-gnu"
        ])
        @test isempty(meta.builds)
        @test isempty(meta.extractions)
        @test isempty(meta.packagings)
        @test length(meta.target_list) == 3
        @test all(os.(meta.target_list) .== "linux")
        @test meta.verbose
        @test meta.archive_dir == joinpath(archive_dir_parent, "archive")
        @test meta.debug_modes == Set(["build-start", "extract-start"])
        @test isempty(meta.dry_run)
        @test meta.disabled_caches == Set(["build", "jll"])
        @test meta.build_hash_list == Set([MultiHash("sha1:"*"0"^40)])
        @test meta.package_hash_list == Set([MultiHash("sha1:"*"1"^40)])
        @test meta.register
        @test meta.universe.register_url == "https://github.com/JuliaRegistries/General"
        @test BinaryBuilder2.target_registry(meta.universe).name == "General"
        @test meta.universe.name == universe_name
        @test meta.universe.deploy_org == "JuliaBinaryWrappers"

        # Don't complain that we didn't actually build this buildhash
        @test pop!(BinaryBuilder2.get_exit_hooks().build_metas) == meta

        # Registry snapshots are given as `<name>=<tree hash>` pairs
        parsed = BinaryBuilder2.parse_build_tarballs_args(["--registry-hashes=General=$("0"^40)"])
        @test parsed[:registry_hashes] == Dict("General" => "0"^40)
        @test_throws ArgumentError BinaryBuilder2.parse_build_tarballs_args(["--registry-hashes=General"])
    end
end
