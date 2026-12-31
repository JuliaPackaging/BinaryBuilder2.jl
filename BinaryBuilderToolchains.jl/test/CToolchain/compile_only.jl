# Included by `runtests.jl` into a module that has already loaded `common.jl`.

@testset "CToolchain" begin
    # `clang -Werror` errors on unused linker flags
    @testset "No linker flags without linking" begin
        for target in (Platform("x86_64", "linux"), Platform("aarch64", "macos"))
            toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target); vendor=:clang,
                                   extra_libdirs=["/opt/prefix/lib"], use_ccache=false)
            with_toolchains([toolchain, htt_toolchain]) do _, env
                mktempdir() do dir
                    write(joinpath(dir, "foo.c"), "int foo(void) { return 42; }\n")
                    for mode in ("-c", "-S", "-E", "-M", "-MM", "-fsyntax-only")
                        cmd = "cd $(dir) && \${CC} -Werror $(mode) foo.c"
                        p, output = capture_output(setenv(`bash -c $(cmd)`, env))
                        success(p) || println(output)
                        @test success(p)
                    end
                end
            end
        end
    end
end
