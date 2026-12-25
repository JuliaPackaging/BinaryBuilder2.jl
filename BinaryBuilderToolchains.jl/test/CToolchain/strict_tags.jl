# Included by `runtests.jl` into a module that has already loaded `common.jl`.

@testset "CToolchain" begin
    # A sanitized target builds with clang against the uninstrumented libc, crt objects and
    # support libraries of the untagged target and compiler-rt's sanitizer runtime, but
    # needs C++ runtimes built for that platform
    @testset "strict tags" begin
        sanitized_target = deepcopy(HostPlatform())
        sanitized_target["sanitize"] = "memory_retval"
        sanitized_cp = CrossPlatform(BBHostPlatform() => sanitized_target)
        @test_throws ArgumentError CToolchain(sanitized_cp; use_ccache=false, vendor=:gcc)
        @test_throws ArgumentError CToolchain(sanitized_cp; use_ccache=false, vendor=:gcc_bootstrap)

        needs_sanitized_build = ("Clang_jll", "libLLVM_jll", "LibStdCxx_jll", "LLVMLibcxx_jll", "LLVMLibunwind_jll")
        for config in (Dict(), Dict(:compiler_runtime => :compiler_rt, :cxx_runtime => :libcxx), Dict(:cxx_runtime => :unsanitized_libstdcxx))
            sanitized = CToolchain(sanitized_cp; use_ccache=false, config...)
            @test BinaryBuilderToolchains.get_vendor(sanitized) == :clang
            for jll in sanitized.deps
                unsanitized = jll.package.name == "LibStdCxx_jll" && get(config, :cxx_runtime, :auto) == :unsanitized_libstdcxx
                @test jll.exempt_from_strict_tags == (unsanitized || jll.package.name ∉ needs_sanitized_build)
            end
            if !isdefined(Base.BinaryPlatforms, :strict_presence_tags)
                # This Julia's platform matching would pick uninstrumented artifacts
                @test_throws r"needs a Julia whose platform matching implements strict tags" prepare(sanitized.deps)
                continue
            end
            instrumented = get(config, :cxx_runtime, :auto) != :unsanitized_libstdcxx
            libcxx = get(config, :cxx_runtime, :auto) == :libcxx
            try
                prepare(sanitized.deps)
            catch e
                # TODO: No instrumented libc++ has been published for this platform yet
                (libcxx && occursin(r"LLVMLib(cxx|unwind)_jll has no artifact for .*sanitize\+memory_retval", sprint(showerror, e))) || rethrow()
                @test_skip libcxx
                continue
            end
            compiler_rt = only(filter(j -> j.package.name == "LLVMCompilerRT_jll", sanitized.deps))
            @test any(isfile(joinpath(path, "lib", "linux", "libclang_rt.msan-x86_64.a")) for path in compiler_rt.artifact_paths)

            # The C++ runtime is instrumented (it calls into the msan runtime) unless
            # `:unsanitized_libstdcxx` was asked for.
            cxx_jll, cxx_lib = if libcxx
                "LLVMLibcxx_jll", "libc++.so.1"
            else
                "LibStdCxx_jll", "libstdc++.so.6"
            end
            cxx_paths = only(filter(j -> j.package.name == cxx_jll, sanitized.deps)).artifact_paths
            cxx_libs = String[]
            for path in cxx_paths, (root, _, files) in walkdir(path)
                append!(cxx_libs, joinpath.(root, filter(==(cxx_lib), files)))
            end
            @test !isempty(cxx_libs)
            @test all(occursin("__msan_", read(lib, String)) == instrumented for lib in cxx_libs)
        end
    end

    # Its JLLs were built for different ABIs
    @testset "retired tag" begin
        target = deepcopy(HostPlatform())
        target["sanitize"] = "memory"
        @test_throws r"`sanitize\+memory` platform tag is retired" CToolchain(CrossPlatform(BBHostPlatform() => target); use_ccache=false)
    end

    # `sanitize+memory_retval` and `sanitize+memory_retval_origins` are separate ABIs.  Both
    # use clang's default convention for parameters and return values.
    @testset "msan ABI: $(sanitize)" for sanitize in ("memory_retval", "memory_retval_origins")
        target = deepcopy(HostPlatform())
        target["sanitize"] = sanitize
        cp = CrossPlatform(BBHostPlatform() => target)
        @test uses_msan(target)
        @test_throws ArgumentError CToolchain(cp; use_ccache=false, vendor=:gcc)

        toolchain = CToolchain(cp; use_ccache=false)
        @test get_vendor(toolchain) == :clang
        # The msan runtime is only available for x86_64
        if !isdefined(Base.BinaryPlatforms, :strict_presence_tags) || arch(target) != "x86_64"
            continue
        end

        # The instrumented libstdc++ is built for this ABI: it tracks origins only for
        # `memory_retval_origins`
        libstdcxx = only(filter(j -> j.package.name == "LibStdCxx_jll", toolchain.deps))
        prepare([libstdcxx])
        libstdcxx_libs = String[]
        for path in libstdcxx.artifact_paths, (root, _, files) in walkdir(path)
            append!(libstdcxx_libs, joinpath.(root, filter(==("libstdc++.so.6"), files)))
        end
        @test !isempty(libstdcxx_libs)
        for lib in libstdcxx_libs
            code = read(lib, String)
            @test occursin("__msan_", code)
            @test occursin("__msan_chain_origin", code) == (sanitize == "memory_retval_origins")
        end

        mktempdir() do dir
            write(joinpath(dir, "add.c"), "int add(int *x, int y) { return *x + y; }\n")
            with_toolchains([toolchain, htt_toolchain]) do _, env
                cd(dir) do
                    env = copy(env)
                    env["BB_WRAPPERS_VERBOSE"] = "true"
                    p, output = capture_output(setenv(`bash -c "\${CC} -O1 -fPIC -c -o add.o add.c"`, env))
                    @test success(p)
                    @test occursin("-fsanitize=memory", output)
                    @test occursin("-fsanitize-memory-track-origins", output) == (sanitize == "memory_retval_origins")
                end
            end
            object = read(joinpath(dir, "add.o"), String)
            # Initialized values are checked, not passed along with their shadow
            @test !occursin("__msan_param_tls", object)
            @test !occursin("__msan_retval_tls", object)
            @test occursin("__msan_warning_with_origin_noreturn", object) == (sanitize == "memory_retval_origins")
            @test occursin("__msan_warning_noreturn", object) == (sanitize == "memory_retval")
        end
    end
end
