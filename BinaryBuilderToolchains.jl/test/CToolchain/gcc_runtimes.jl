# Included by `runtests.jl` into a module that has already loaded `common.jl`.

# Checks of the GCC runtime libraries and headers we ship (`GCC_jll`, `LibStdCxx_jll`,
# `GCC_support_libraries_jll`, `GCC_crt_objects_jll`) that compiling the testsuite alone
# would not notice.

using ObjectFile
using ObjectFile: readmeta, sdk_version, min_os_version

# Compile `code` (written to `name` in `dir`) with `compiler` (an env var such as `CC`) and
# any extra `flags`, returning the process and its combined output.
function compile_snippet(env, dir, name, code, compiler, flags...)
    src = joinpath(dir, name)
    write(src, code)
    return capture_output(setenv(Cmd(["/bin/bash", "-c", "\$$(compiler) \"\$@\"", "--", flags..., src]), env; dir))
end

# The Mach-O slices of every runtime dylib deployed below `prefix`
function gcc_runtime_dylibs(prefix)
    dylibs = String[]
    for (root, _, files) in walkdir(prefix)
        for f in files
            if endswith(f, ".dylib") && occursin(r"^lib(stdc\+\+|gcc_s|gomp|atomic|quadmath|ssp|itm|asan|ubsan)", f)
                push!(dylibs, joinpath(root, f))
            end
        end
    end
    return dylibs
end
macho_slices(f, path) = readmeta(path) do ohs
    map(f, ohs isa ObjectFile.MachO.MachOHandle ? [ohs] : collect(ohs))
end

const hello_cxx = """
#include <iostream>
int main() { std::cout << "hello" << std::endl; return 0; }
"""

const openmp_c = """
#include <omp.h>
#include <stdio.h>
int main() {
    int n = 0;
    #pragma omp parallel reduction(+:n)
    n += 1;
    printf("%d %d\\n", n > 0, omp_get_max_threads() > 0);
    return 0;
}
"""

@testset "GCC runtimes" begin
    host = BBHostPlatform()
    targets = [
        HostPlatform(),
        Platform("x86_64", "linux"; libc="musl"),
        Platform("aarch64", "linux"),
        Platform("riscv64", "linux"),
        Platform("i686", "windows"),
        Platform("x86_64", "windows"),
        Platform("x86_64", "macos"),
        Platform("x86_64", "macos"; os_version="17"),
        Platform("aarch64", "macos"),
        Platform("x86_64", "freebsd"; os_version="14.1"),
    ]
    for target in targets
        platform = CrossPlatform(host => target)
        toolchain = CToolchain(platform; vendor=:gcc, use_ccache=false)
        gcc_version = toolchain.binutils_toolchain.gcc_version
        with_toolchains([toolchain, htt_toolchain]) do prefix, env
            mktempdir() do dir
                @testset "$(triplet(target))" begin
                    # The GCC runtime library directory the wrapper passes to the linker
                    # exists and holds `libgcc_s`
                    if Sys.islinux(target) || Sys.isfreebsd(target)
                        @testset "runtime libdir" begin
                            cc = read(readchomp(setenv(`bash -c "command -v \$CC"`, env)), String)
                            m = match(r"\"-L\$\(dirname \"\$\{WRAPPER_DIR\}\"\)/gcc/([^\"]+)\"", cc)
                            @test m !== nothing
                            libdir = joinpath(prefix, "gcc", m[1])
                            @test isdir(libdir)
                            @test isdir(libdir) && any(startswith("libgcc_s.so"), readdir(libdir))
                        end
                    end

                    # g++ searches the triplet-prefixed C++ header directory
                    @testset "C++ include dir" begin
                        p, out = capture_output(setenv(`bash -c "\$CXX -v -E -x c++ /dev/null -o /dev/null"`, env))
                        @test success(p)
                        # (On macOS the compiler's triplet carries the default deployment target's darwin version.
                        # The directory is named for GCC's own version, which shares only its major and minor
                        # versions with `GCC_jll`'s.)
                        @test occursin(Regex("/$(arch(target))-[^/]+/include/c\\+\\+/$(gcc_version.major)\\.$(gcc_version.minor)\\.\\d+\\n"), out)
                    end

                    @testset "C++ iostream" begin
                        p, out = compile_snippet(env, dir, "hello.cpp", hello_cxx, "CXX", "-o", "hello_cxx")
                        success(p) || println(out)
                        @test success(p)
                        if target == HostPlatform()
                            @test readchomp(setenv(`$(joinpath(dir, "hello_cxx"))`, env)) == "hello"
                        end
                    end

                    @testset "OpenMP" begin
                        p, out = compile_snippet(env, dir, "omp.c", openmp_c, "CC", "-fopenmp", "-Wformat", "-Werror", "-o", "omp")
                        success(p) || println(out)
                        @test success(p)
                        if target == HostPlatform()
                            @test readchomp(setenv(`$(joinpath(dir, "omp"))`, env)) == "1 1"
                        end
                    end

                    if Sys.iswindows(target)
                        @testset "windows.h" begin
                            code = """
                            #include <windows.h>
                            int main() { return GetCurrentProcessId() == 0; }
                            """
                            p, out = compile_snippet(env, dir, "win.c", code, "CC", "-o", "win.exe")
                            success(p) || println(out)
                            @test success(p)
                        end

                        # PR116159: `<iostream>` references `std::ios_base_library_init()`
                        # only on ELF, and libstdc++ still exports it on Windows.
                        @testset "ios_base_library_init" begin
                            p, out = compile_snippet(env, dir, "ios.cpp", hello_cxx, "CXX", "-c", "-o", "ios.o")
                            @test success(p)
                            p, undefs = capture_output(setenv(`bash -c "\$NM -u ios.o"`, env; dir))
                            @test success(p)
                            @test !occursin("ios_base_library_init", undefs)

                            dlls = String[]
                            for (root, _, files) in walkdir(prefix)
                                append!(dlls, joinpath.(root, filter(==("libstdc++-6.dll"), files)))
                            end
                            @test !isempty(dlls)
                            for dll in dlls
                                p, exports = capture_output(setenv(`bash -c "\$OBJDUMP -p '$(dll)'"`, env))
                                @test success(p)
                                @test occursin(r"\b_?_ZSt21ios_base_library_initv\b", exports)
                            end
                        end
                    end

                    if Sys.isapple(target)
                        # Recent macOS refuses dylibs whose recorded SDK version is 0; the
                        # SDK may be recorded in either LC_BUILD_VERSION or LC_VERSION_MIN_MACOSX.
                        @testset "dylib SDK versions" begin
                            dylibs = gcc_runtime_dylibs(prefix)
                            @test any(f -> startswith(basename(f), "libstdc++"), dylibs)
                            @test any(f -> startswith(basename(f), "libgcc_s.1"), dylibs)
                            for dylib in dylibs
                                for (sdk, minos) in macho_slices(oh -> (sdk_version(oh), min_os_version(oh)), dylib)
                                    @testset "$(basename(dylib))" begin
                                        @test sdk !== nothing && sdk >= v"11"
                                        # Built for the default deployment target, macOS 10.10 on x86_64
                                        @test minos !== nothing && minos <= (arch(target) == "x86_64" ? v"10.10" : v"11")
                                    end
                                end
                            end
                        end
                    end
                    if Sys.isapple(target) && arch(target) == "x86_64"
                        @testset "macOS 10.8 deployment target" begin
                            for (compiler, name, code) in (("CC", "old.c", "int main() { return 0; }\n"),
                                                           ("CXX", "old.cpp", hello_cxx))
                                p, out = compile_snippet(env, dir, name, code, compiler, "-mmacosx-version-min=10.8", "-o", "old")
                                success(p) || println(out)
                                @test success(p)
                            end
                        end
                    end

                    if Sys.islinux(target) && libc(target) == "glibc" && arch(target) in ("x86_64", "i686")
                        # Deep recursion that overflows the main thread's stack unless
                        # `-fsplit-stack` grows it on demand.
                        @testset "-fsplit-stack" begin
                            code = """
                            #include <stdio.h>
                            #include <string.h>
                            static int recurse(int n) {
                                volatile char buf[1024];
                                memset((char *)buf, 1, sizeof(buf));
                                return n == 0 ? buf[0] : recurse(n - 1) + buf[1];
                            }
                            int main() { printf("%d\\n", recurse(100000)); return 0; }
                            """
                            p, out = compile_snippet(env, dir, "split.c", code, "CC", "-O0", "-fsplit-stack", "-o", "split")
                            success(p) || println(out)
                            @test success(p)
                            if target == HostPlatform()
                                @test readchomp(setenv(`bash -c "ulimit -s 8192; ./split"`, env; dir)) == "100001"
                            end
                        end
                    end
                end
            end
        end
    end

    # On Windows, clang links our libstdc++ with lld, which (unlike GNU ld) rejects any
    # undefined reference; check that a program using `<iostream>` links cleanly.
    @testset "clang + libstdc++ $(triplet(target))" for target in (Platform("i686", "windows"), Platform("x86_64", "windows"))
        toolchain = CToolchain(CrossPlatform(host => target); vendor=:clang, cxx_runtime=:libstdcxx, use_ccache=false)
        with_toolchains([toolchain, htt_toolchain]) do prefix, env
            mktempdir() do dir
                p, out = compile_snippet(env, dir, "hello.cpp", hello_cxx, "CXX", "-o", "hello.exe")
                success(p) || println(out)
                @test success(p)
            end
        end
    end

    # Both GCC and clang link FreeBSD programs against GCC's `libgcc_s`, the one Julia
    # ships, so a library that needs one of its symbols that FreeBSD's `libgcc_s` lacks
    # (as `libgfortran` needs `__cpu_model@GCC_4.8.0`) can be linked against.
    @testset "GCC's libgcc_s $(vendor) $(triplet(target))" for vendor in (:gcc, :clang),
            target in (Platform("x86_64", "freebsd"; os_version="14.1"), Platform("aarch64", "freebsd"; os_version="14.1"))
        toolchain = CToolchain(CrossPlatform(host => target); vendor, use_ccache=false)
        with_toolchains([toolchain, htt_toolchain]) do prefix, env
            mktempdir() do dir
                # `__emutls_get_address` is in GCC's `libgcc_s` but not FreeBSD's; bind it to
                # `libgcc_s` rather than the static `libgcc`.
                p, out = compile_snippet(env, dir, "emutls.c",
                    "void *__emutls_get_address(void *); void *get(void *p) { return __emutls_get_address(p); }\n",
                    "CC", "-shared", "-fPIC", "-nodefaultlibs", "-Wl,--no-undefined", "-lgcc_s", "-lc", "-o", "libemutls.so")
                success(p) || println(out)
                @test success(p)

                write(joinpath(dir, "main.c"), "void *get(void *); int main() { return get(0) != 0; }\n")
                p, out = capture_output(setenv(`/bin/bash -c "\$CC main.c -L. -lemutls -o main"`, env; dir))
                success(p) || println(out)
                @test success(p)
            end
        end
    end
end
