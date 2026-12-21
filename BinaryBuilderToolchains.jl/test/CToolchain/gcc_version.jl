# Included by `runtests.jl` into a module that has already loaded `common.jl`.

# Build with an older (`gcc_version = 6`) and a newer (`gcc_version = 15`) GCC family than
# the default, and check that the compiler, its C++ headers and the libstdc++ that binaries
# link against all come from it.

# The newest `GLIBCXX_3.4.N` symbol version that the binary at `path` needs
function newest_glibcxx_needed(env, path)
    p, out = capture_output(setenv(`bash -c "\$OBJDUMP -T '$(path)'"`, env))
    @test success(p)
    versions = [parse(Int, m.captures[1]) for m in eachmatch(r"GLIBCXX_3\.4\.(\d+)", out)]
    return isempty(versions) ? 0 : maximum(versions)
end

const gcc6_cxx = """
#include <iostream>
#include <string>
#include <vector>
int main() {
    std::vector<std::string> words = {"hello", "gcc"};
    std::string s;
    for (const auto & w : words) s += w;
    std::cout << s << std::endl;
    return 0;
}
"""

@testset "gcc_version = 6" begin
    host = BBHostPlatform()
    for (target, vendor) in ((HostPlatform(), :gcc), (HostPlatform(), :clang), (Platform("x86_64", "windows"), :gcc))
        platform = CrossPlatform(host => target)
        toolchain = CToolchain(platform; vendor, cxx_runtime=:libstdcxx, use_ccache=false, gcc_version=6)
        with_toolchains([toolchain, htt_toolchain]) do prefix, env
            mktempdir() do dir
                @testset "$(triplet(target)) $(vendor)" begin
                    if vendor == :gcc
                        @test startswith(readchomp(setenv(`bash -c "\$CC -dumpversion"`, env)), "6")
                    end
                    # The C++ headers are GCC 6's
                    p, out = capture_output(setenv(`bash -c "\$CXX -v -E -x c++ /dev/null -o /dev/null"`, env))
                    @test success(p)
                    @test occursin(r"/include/c\+\+/6\.5\.0\n", out)

                    exe = Sys.iswindows(target) ? "hello.exe" : "hello"
                    write(joinpath(dir, "hello.cpp"), gcc6_cxx)
                    p, out = capture_output(setenv(`bash -c "\$CXX -o $(exe) hello.cpp"`, env; dir))
                    success(p) || println(out)
                    @test success(p)
                    if target == HostPlatform()
                        @test readchomp(setenv(`$(joinpath(dir, exe))`, env)) == "hellogcc"
                        # GCC 6's libstdc++ is `libstdc++.so.6.0.22`
                        @test 0 < newest_glibcxx_needed(env, joinpath(dir, exe)) <= 22
                    end
                end
            end
        end
    end
end

# C++23's `<print>`, which GCC 14 and later have
const gcc15_cxx = """
#include <print>
#include <ranges>
#include <vector>
int main() {
    std::vector<int> v = {1, 2, 3};
    std::println("{}", v | std::views::transform([](int x) { return x * x; }));
    return 0;
}
"""

@testset "gcc_version = 15" begin
    host = BBHostPlatform()
    for (target, vendor) in ((HostPlatform(), :gcc), (HostPlatform(), :clang), (Platform("x86_64", "windows"), :gcc))
        platform = CrossPlatform(host => target)
        toolchain = CToolchain(platform; vendor, cxx_runtime=:libstdcxx, use_ccache=false, gcc_version=15)
        with_toolchains([toolchain, htt_toolchain]) do prefix, env
            mktempdir() do dir
                @testset "$(triplet(target)) $(vendor)" begin
                    if vendor == :gcc
                        @test startswith(readchomp(setenv(`bash -c "\$CC -dumpversion"`, env)), "15")
                    end
                    # The C++ headers are GCC 15's
                    p, out = capture_output(setenv(`bash -c "\$CXX -v -E -x c++ /dev/null -o /dev/null"`, env))
                    @test success(p)
                    @test occursin(r"/include/c\+\+/15\.\d+\.\d+\n", out)

                    exe = Sys.iswindows(target) ? "hello.exe" : "hello"
                    write(joinpath(dir, "hello.cpp"), gcc15_cxx)
                    # On Windows, `std::print`'s terminal output is in `libstdc++exp`
                    libs = Sys.iswindows(target) ? "-lstdc++exp" : ""
                    p, out = capture_output(setenv(`bash -c "\$CXX -std=c++23 -O2 -o $(exe) hello.cpp $(libs)"`, env; dir))
                    success(p) || println(out)
                    @test success(p)
                    if target == HostPlatform()
                        @test readchomp(setenv(`$(joinpath(dir, exe))`, env)) == "[1, 4, 9]"
                        # GCC 15's libstdc++ is `libstdc++.so.6.0.34`
                        @test 0 < newest_glibcxx_needed(env, joinpath(dir, exe)) <= 34
                    end
                end
            end
        end
    end
end
