# Included by `runtests.jl` into a module that has already loaded `common.jl`.

@testset "CToolchain" begin
    @testset "Build IDs" begin
        for (target, section) in ((Platform("x86_64", "linux"), ".note.gnu.build-id"),
                                  (Platform("x86_64", "freebsd"; os_version="14.1"), ".note.gnu.build-id"),
                                  (Platform("x86_64", "windows"), ".buildid"),
                                  (Platform("aarch64", "macos"), nothing)),
            vendor in (:gcc, :clang)

            toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target); vendor, use_ccache=false)
            with_toolchains([toolchain, htt_toolchain]) do _, env
                @testset "$(triplet(target)) - $(vendor)" begin
                    mktempdir() do dir
                        write(joinpath(dir, "foo.c"), "int foo(void) { return 42; }\n")
                        function link(name, flags)
                            cmd = "cd $(dir) && \${CC} $(flags) -o $(name) foo.c"
                            p, output = capture_output(setenv(`bash -c $(cmd)`, env))
                            success(p) || println(output)
                            @test success(p)
                            @test !occursin(r"build.id"i, output)
                            return joinpath(dir, name)
                        end
                        has_build_id(path) = open(path) do io
                            any(s -> section_name(s) == section, Sections(only(readmeta(io))))
                        end

                        lib = link("foo.dll", "-shared")
                        if section !== nothing
                            @test has_build_id(lib)
                            @test read(lib) == read(link("foo.dll", "-shared"))
                        end
                        if Sys.islinux(target)
                            # Builds can override the build ID, and `-r` should not add one
                            @test !has_build_id(link("foo_none.dll", "-shared -Wl,--build-id=none"))
                            @test !has_build_id(link("foo_r.o", "-r -nostdlib"))
                        end
                    end
                end
            end
        end
    end
end
