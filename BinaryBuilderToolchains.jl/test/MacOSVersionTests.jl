using Test, BinaryBuilderToolchains, BinaryBuilderPlatformExtensions, Base.BinaryPlatforms
using BinaryBuilderToolchains: macos_target_kernel_version, default_macos_kernel_version,
                               macos_sdk_platform, toolchain_jll_triplet,
                               macos_gcc_platform, gcc_jll_triplet,
                               add_macos_flags, gcc_wrappers, clang_wrappers, binutils_wrappers,
                               generate_cmake_toolchain_file
using BinaryBuilderSources: JLLSource, prepare

@testset "macOS deployment target" begin
    host = Platform("x86_64", "linux")
    # (target, expected darwin kernel version, expected macOS version)
    cases = [
        (Platform("x86_64", "macos"), v"14", "10.10"),
        (Platform("aarch64", "macos"), v"20", "11.0"),
        (Platform("x86_64", "macos"; os_version="14"), v"14", "10.10"),
        (Platform("x86_64", "macos"; os_version="16"), v"16", "10.12"),
        (Platform("x86_64", "macos"; os_version="20"), v"20", "11.0"),
        (Platform("aarch64", "macos"; os_version="20"), v"20", "11.0"),
    ]

    @testset "macos_target_kernel_version" begin
        @test default_macos_kernel_version("x86_64") == v"14"
        @test default_macos_kernel_version("aarch64") == v"20"
        @test_throws ArgumentError default_macos_kernel_version("armv7l")
        @test_throws ArgumentError macos_target_kernel_version(Platform("x86_64", "linux"))
        # Deployment targets newer than the SDK are rejected
        @test_throws ArgumentError macos_target_kernel_version(Platform("aarch64", "macos"; os_version="21"))
        @test_throws ArgumentError toolchain_env(BinutilsToolchain(CrossPlatform(host => Platform("aarch64", "macos"; os_version="21")), :clang), "/prefix")
        for (target, kver, _) in cases
            @test macos_target_kernel_version(target) == kver
        end
        # The platform passed in is left untouched
        p = Platform("x86_64", "macos")
        macos_target_kernel_version(p)
        @test os_version(p) === nothing
    end

    @testset "macos_sdk_platform" begin
        @test_throws ArgumentError macos_sdk_platform(Platform("x86_64", "linux"))
        @test toolchain_jll_triplet(Platform("x86_64", "linux")) == "x86_64-linux-gnu"
        for (target, _, _) in cases
            sdk_target = macos_sdk_platform(target)
            @test os_version(sdk_target) == v"20"
            @test toolchain_jll_triplet(target) == "$(arch(target))-apple-darwin20"
            @test macos_sdk_platform(CrossPlatform(host => target)).target == sdk_target
        end
    end

    @testset "macos_gcc_platform" begin
        @test_throws ArgumentError macos_gcc_platform(Platform("x86_64", "linux"))
        @test gcc_jll_triplet(Platform("x86_64", "linux")) == "x86_64-linux-gnu"
        for (target, _, _) in cases
            gcc_target = macos_gcc_platform(target)
            @test os_version(gcc_target) == default_macos_kernel_version(arch(target))
            @test gcc_jll_triplet(target) == (arch(target) == "x86_64" ? "x86_64-apple-darwin14" : "aarch64-apple-darwin20")
            @test macos_gcc_platform(CrossPlatform(host => target)).target == gcc_target
        end
    end

    for (target, kver, mver) in cases
        cp = CrossPlatform(host => target)
        @testset "$(triplet(target))" begin
            # Toolchains keep the user-visible platform as given
            @test triplet(CToolchain(cp).platform.target) == triplet(target)

            # The SDK and LLVM toolchain JLLs are installed for the SDK's `os_version`, the
            # GCC JLLs for the architecture's default deployment target
            jll_triplet = "$(arch(target))-apple-darwin20"
            gcc_triplet = gcc_jll_triplet(target)
            gcc_osver = default_macos_kernel_version(arch(target))
            sdk_jlls = ("macOSSDK_jll", "CCTools_jll", "LLVMCompilerRT_jll", "Clang_jll")
            gcc_jlls = ("GCC_jll", "GCCBootstrapManual_jll", "GCC_support_libraries_jll", "GCC_crt_objects_jll", "LibStdCxx_jll")
            for (vendor, cxx_runtime) in ((:gcc, :auto), (:gcc_bootstrap, :auto), (:clang, :auto), (:clang, :libstdcxx))
                toolchain = CToolchain(cp; vendor, cxx_runtime, use_ccache=false)
                srcs = toolchain_sources(toolchain)
                jlls = filter(s -> s isa JLLSource && s.package.name ∈ (sdk_jlls..., gcc_jlls...), srcs)
                @test "macOSSDK_jll" ∈ [jll.package.name for jll in jlls]
                if vendor != :clang || cxx_runtime == :libstdcxx
                    @test any(jll -> jll.package.name ∈ gcc_jlls, jlls)
                end
                for jll in jlls
                    jll_target = jll.platform isa CrossPlatform ? jll.platform.target : jll.platform
                    @test os_version(jll_target) == (jll.package.name ∈ sdk_jlls ? v"20" : gcc_osver)
                end
                # Every JLL has an artifact for the platform it is requested for
                prepare(jlls)
                @test all(jll -> !isempty(jll.artifact_paths), jlls)
                # The SDK is installed under the SDK's triplet for both GCC and clang
                sdk = only(filter(s -> s.package.name == "macOSSDK_jll", jlls))
                @test sdk.target == joinpath(vendor == :clang ? "clang" : "gcc", jll_triplet)
            end

            # Binutils wrappers keep the target's names, but run the binaries the JLLs ship
            mktempdir() do dir
                binutils_wrappers(BinutilsToolchain(cp, :clang), dir)
                as_wrapper = read(joinpath(dir, "$(triplet(target))-as"), String)
                @test occursin("/bin/$(jll_triplet)-as", as_wrapper)
                @test occursin("CCTOOLS_CLANG_AS_EXECUTABLE='$(triplet(target))-clang-as'", as_wrapper)
                @test isfile(joinpath(dir, "$(triplet(target))-clang-as"))
                @test occursin("--target=$(triplet(target))", read(joinpath(dir, "$(triplet(target))-clang-as"), String))
                ld_wrapper = read(joinpath(dir, "$(triplet(target))-ld"), String)
                @test occursin("/bin/$(jll_triplet)-ld", ld_wrapper)
                @test occursin("PRE_FLAGS+=( \"-sdk_version\" \"$(mver)\" )", ld_wrapper)

                # GCC finds the `as`, `ld` and `dsymutil` wrappers under its own triplet
                gcc_ld = read(joinpath(dir, "$(gcc_triplet)-ld"), String)
                @test occursin("PRE_FLAGS+=( \"-sdk_version\" \"$(mver)\" )", gcc_ld)
                @test occursin("/bin/$(jll_triplet)-ld", gcc_ld)
                gcc_as = read(joinpath(dir, "$(gcc_triplet)-as"), String)
                @test occursin("-mmacosx-version-min=$(mver)", gcc_as)
                @test occursin("/bin/$(jll_triplet)-as", gcc_as)
                @test occursin("/bin/dsymutil", read(joinpath(dir, "$(gcc_triplet)-dsymutil"), String))
            end

            # Binutils exports the deployment target
            env = toolchain_env(BinutilsToolchain(cp, :clang), "/prefix")
            @test env["MACOSX_DEPLOYMENT_TARGET"] == mver

            for vendor in (:gcc, :clang)
                toolchain = CToolchain(cp; vendor, use_ccache=false)
                io = IOBuffer()
                add_macos_flags(io, toolchain)
                flags = String(take!(io))
                @test occursin("-mmacosx-version-min=$(mver)", flags)
                @test !occursin("-sdk_version", flags)
                @test occursin("-D_DARWIN_FEATURE_CLOCK_GETTIME=0", flags) == (vendor == :gcc && kver < v"16")

                # Generated compiler wrappers carry the deployment target
                mktempdir() do dir
                    gen = vendor == :gcc ? gcc_wrappers : clang_wrappers
                    gen(toolchain, dir)
                    wrapper = joinpath(dir, "$(triplet(target))-$(vendor == :gcc ? "gcc" : "clang")")
                    @test isfile(wrapper)
                    wrapper_src = read(wrapper, String)
                    @test occursin("-mmacosx-version-min=$(mver)", wrapper_src)
                    @test occursin("-mlinker-version=", wrapper_src) == (vendor == :clang)
                    if vendor == :gcc
                        @test occursin("/bin/$(gcc_triplet)-gcc", wrapper_src)
                        @test occursin("--sysroot=\$(dirname \"\${WRAPPER_DIR}\")/gcc/$(jll_triplet)", wrapper_src)
                    else
                        @test occursin("--target=$(triplet(target))", wrapper_src)
                        @test occursin("--sysroot=\$(dirname \"\${WRAPPER_DIR}\")/clang/$(jll_triplet)", wrapper_src)
                    end
                end
            end

            # The bootstrap GCC's executables are named after the GCC JLLs' triplet too
            mktempdir() do dir
                gcc_wrappers(CToolchain(cp; vendor=:gcc_bootstrap, use_ccache=false), dir)
                @test occursin("/bin/$(gcc_triplet)-gcc", read(joinpath(dir, "$(triplet(target))-gcc"), String))
            end

            # CMake toolchain file reports the matching Darwin version
            io = IOBuffer()
            generate_cmake_toolchain_file(CMakeToolchain(cp), io)
            cmake = String(take!(io))
            @test occursin("set(CMAKE_SYSTEM_VERSION $(kver.major).$(kver.minor))", cmake)
            @test occursin("set(DARWIN_MAJOR_VERSION $(kver.major))", cmake)
        end
    end
end
