# Included by `runtests.jl` into a module that has already loaded `common.jl`.
# `target` is defined by `runtests.jl`.

# Ensure that `make compile-all` of the Fortran test suite works for `target` with the C
# compiler of every `CToolchain` vendor: in particular, that `$CC` links `-lgfortran`.
@testset "FortranToolchain compile-all" begin
    target_platform = CrossPlatform(BBHostPlatform() => target)
    for vendor in (:auto, :gcc, :clang)
        toolchains = [
            CToolchain(target_platform; vendor, use_ccache=false),
            FortranToolchain(target_platform),
            htt_toolchain,
        ]
        with_toolchains(toolchains) do prefix, env
            @testset "$(triplet(target)) - $(vendor)" begin
                p, output = capture_output(setenv(`bash -c "\$FC --version"`, env))
                @test success(p)
                cd(joinpath(testsuite_dir, "FortranToolchain")) do
                    p, output = capture_output(setenv(`bash -c "make clean-all && make compile-all"`, env))
                    if !success(p)
                        println(output)
                    end
                    @test success(p)
                end
            end
        end
    end
end
