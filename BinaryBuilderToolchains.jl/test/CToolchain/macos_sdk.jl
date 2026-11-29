# Included by `runtests.jl` into a module that has already loaded `common.jl`.

@testset "CToolchain" begin
    # Ensure that linked macOS binaries record the deployment target as their SDK version
    # rather than 0.0 (from GCC's `-platform_version`) or the Darwin version (`ld64`'s
    # default), which dyld treats as a newer SDK than any it enforces checks for.
    @testset "macos sdk version" begin
        tagged_targets = filter(Sys.isapple, supported_platforms(CToolchain))
        untagged_targets = [Platform(arch(p), "macos") for p in tagged_targets]
        for macos_target in vcat(tagged_targets, untagged_targets),
            (vendor, linker) in ((:clang, :lld), (:clang, :ld), (:gcc, :ld))
            macos_cp = CrossPlatform(BBHostPlatform() => macos_target)
            toolchain = CToolchain(macos_cp; vendor, linker, use_ccache=false)
            with_toolchains([toolchain, htt_toolchain]) do prefix, env
                mktempdir() do dir
                    write(joinpath(dir, "foo.c"), "int foo(void) { return 0; }\nint main(void) { return foo(); }\n")
                    function sdk_of(cmd, out)
                        @test success(setenv(cmd, env))
                        return macho_sdk(out)
                    end
                    expected_sdk = VersionNumber(env["MACOSX_DEPLOYMENT_TARGET"])
                    @test sdk_of(`cc -o $(dir)/foo $(dir)/foo.c`, "$(dir)/foo") == expected_sdk
                    @test sdk_of(`cc -shared -o $(dir)/libfoo.dylib $(dir)/foo.c`, "$(dir)/libfoo.dylib") == expected_sdk

                    # `-v` links get none of the compiler wrappers' link flags; GCC's still
                    # take the SDK version from the `ld` wrapper
                    if vendor == :gcc
                        @test sdk_of(`cc -v -o $(dir)/foo_v $(dir)/foo.c`, "$(dir)/foo_v") == expected_sdk
                    end
                end
            end
        end
    end
end
