export CToolchain
using Pkg, SHA
using Pkg.Types: PackageSpec, VersionSpec

"""
    oldest_glibc_version(target::AbstractPlatform)

Return the oldest glibc version that `CToolchain` supports for Linux `target`.
"""
function oldest_glibc_version(target::AbstractPlatform)
    if arch(target) ∈ ("x86_64", "i686", "powerpc64le")
        return v"2.17"
    elseif arch(target) ∈ ("armv6l", "armv7l", "aarch64")
        return v"2.19"
    elseif arch(target) == "riscv64"
        return v"2.35"
    end
    throw(ArgumentError("Unknown oldest glibc version for architecture '$(arch(target))'!"))
end

"""
    glibc_jll_versionspec(glibc_version::VersionNumber)

Return a `VersionSpec` matching the `Glibc_jll` releases that provide `glibc_version`: any
release with the same major and minor version, the newest of which gets installed.
"""
glibc_jll_versionspec(glibc_version::VersionNumber) =
    VersionSpec("$(glibc_version.major).$(glibc_version.minor)")

struct CToolchain <: AbstractToolchain
    platform::CrossPlatform

    # When installing the C toolchain, we are going to generate compiler
    # wrapper scripts, and they will point to one vendor (e.g. GCC or clang)
    # as the default compiler; set `vendor` to force a choice one way
    # or the other, or leave it to default to a smart per-platform choice.
    vendor::Symbol
    deps::Vector{JLLSource}

    # Allows adding a special prefix to the beginning of our wrapper scripts.
    # Used to force the host toolchain to have e.g. `build-x86_64-linux-gnu-gcc`
    # which is separate from `x86_64-linux-gnu-gcc`, which has different automatic
    # include directories, for instance.  Defaults to `""`
    wrapper_prefixes::Vector{String}

    # Allows adding special prefix(es) to the beginning of our environment variables.
    # This enables defining `CC` and `TARGETCC` and `TARGET_CC`, if we so wish.
    env_prefixes::Vector{String}

    # If this is set to true (which is the default) we won't allow packages
    # to specify a `-march`; we're in control of that.
    lock_microarchitecture::Bool

    # If this is set to true (which is the default) we allow `ccache` to accelerate
    # our compilation and linking with `gcc` and `clang`.
    use_ccache::Bool

    # Clang options, we can use different runtime libs (:libgcc, :compiler_rt),
    # different c++ runtimes (:libstdcxx, :libcxx), and different linkers (:ld, :lld).
    # See `get_linker()` for what `:auto` picks.
    compiler_runtime::Symbol
    cxx_runtime::Symbol
    linker::Symbol

    # Extra compiler and linker flags that should be inserted.
    extra_cflags::Vector{String}
    extra_ldflags::Vector{String}

    # Extra library directories, e.g. `/workspace/destdir/${target}/lib` in BinaryBuilder.
    # Each one is added as `-L<dir>` and, on ELF targets, as `-Wl,-rpath-link,<dir>`, so
    # that the linker also finds the dependencies of the libraries it finds there.
    # Our `pkg-config` wrappers search `<dir>/pkgconfig`, `<dir>/../share/pkgconfig` and
    # `<dir>/../libdata/pkgconfig`.
    extra_libdirs::Vector{String}

    # Cache key that we use to store our generated wrappers
    cache_key::String

    # We internally create a BinutilsToolchain
    binutils_toolchain::BinutilsToolchain

    function CToolchain(platform::CrossPlatform;
                        vendor = :auto,
                        env_prefixes = [""],
                        wrapper_prefixes = ["\${triplet}-", ""],
                        lock_microarchitecture = true,
                        use_ccache = true,
                        # The `GCC_jll` version (and so the libstdc++, libgcc, etc.) to use: a
                        # `VersionSpec`, a major version (`14`, `"14"`, `v"14"`), a list of
                        # those in order of preference, or `nothing` for the newest available.
                        # See `select_gcc_family()`.
                        gcc_version = nothing,
                        # The version of `Binutils_jll`, e.g. `v"2.41.1"`
                        binutils_version = default_binutils_version,
                        llvm_version = VersionSpec("17"),
                        glibc_version = :oldest,
                        compiler_runtime = :auto,
                        cxx_runtime = :auto,
                        linker = :auto,
                        extra_cflags = String[],
                        extra_ldflags = String[],
                        extra_libdirs = String[])
        function _check_valid(val, valid_set, name)
            if val ∉ valid_set
                throw(ArgumentError("Invalid value '$(val)' for `$(name)`, must be one of $(valid_set)"))
            end
        end
        valid_vendors = (:auto, :gcc, :clang, :bootstrap, :gcc_bootstrap, :clang_bootstrap)
        _check_valid(vendor, valid_vendors, "vendor")

        valid_cxx_runtimes = (:auto, :libcxx, :libstdcxx, :unsanitized_libstdcxx)
        _check_valid(cxx_runtime, valid_cxx_runtimes, "cxx_runtime")

        valid_compiler_runtimes = (:auto, :libgcc, :compiler_rt)
        _check_valid(compiler_runtime, valid_compiler_runtimes, "compiler_runtime")

        valid_linkers = (:auto, :ld, :lld)
        _check_valid(linker, valid_linkers, "linker")

        if sanitize(target_if_crossplatform(platform)) == "memory"
            throw(ArgumentError("The `sanitize+memory` platform tag is retired, as its JLLs were built for different ABIs; use `memory_retval`, or `memory_retval_origins` to track origins"))
        end
        if uses_msan(target_if_crossplatform(platform)) && get_vendor(vendor, platform) ∈ (:gcc, :gcc_bootstrap)
            throw(ArgumentError("GCC does not support MemorySanitizer; use a clang vendor for $(triplet(target_if_crossplatform(platform)))"))
        end
        if get_vendor(vendor, platform) ∈ (:gcc, :gcc_bootstrap)
            if cxx_runtime == :libcxx
                throw(ArgumentError("GCC cannot use libcxx, must use libstdc++!"))
            end
            if compiler_runtime == :compiler_rt
                throw(ArgumentError("GCC cannot use compiler_rt, must use libgcc!"))
            end
            if linker == :lld
                throw(ArgumentError("GCC toolchains don't ship lld, must use ld!"))
            end
        end

        if isempty(wrapper_prefixes)
            throw(ArgumentError("Cannot have empty wrapper prefixes!  Did you mean [\"\"]?"))
        end
        if isempty(env_prefixes)
            throw(ArgumentError("Cannot have empty env prefixes!  Did you mean [\"\"]?"))
        end

        if os(platform.target) == "linux" && isa(glibc_version, Symbol)
            # If the user asks for the oldest version of glibc, figure out what platform we're
            # building for, and use an appropriate version.
            if glibc_version == :oldest
                glibc_version = oldest_glibc_version(platform.target)
            else
                throw(ArgumentError("Invalid magic glibc_version argument :$(glibc_version)"))
            end
        end

        gcc_family_spec = nothing
        if uses_gcc_family(get_vendor(vendor, platform), platform, compiler_runtime, cxx_runtime)
            gcc_family_spec = select_gcc_family(gcc_version, platform.target)
        end
        deps = jll_source_selection(
            get_vendor(vendor, platform),
            platform,
            gcc_family_spec,
            llvm_version,
            glibc_version,
            use_ccache,
            compiler_runtime,
            cxx_runtime,
        )
        # `pkgconf` runs on the host; our `pkg-config` wrappers point it at the target's `.pc` files.
        # It only reads `.pc` files, so it is not built per value of any strict tag.
        push!(deps, JLLSource("pkgconf_jll", platform.host; target="pkgconf", exempt_from_strict_tags=true))
        check_jll_pins(deps)

        # Concretize the JLLSource's `PackageSpec`'s version (and UUID) now:
        resolve_versions!(deps; julia_version=nothing)

        # The GCC family version the wrappers are generated for
        gcc_family_version = nothing
        for name in GCC_FAMILY_JLLS
            jll = get_jll(deps, name)
            if jll !== nothing
                gcc_family_version = jll.package.version
                break
            end
        end

        gcc_version = nothing
        for name in ("GCC", "GCCBootstrap")
            jll = get_jll(deps, string(name, "_jll"))
            if jll !== nothing
                gcc_version = jll.package.version
                break
            end
        end

        gcc_jll = get_jll(deps, "GCC_jll")
        if gcc_jll !== nothing
            check_gcc_binutils(gcc_jll.package.version, binutils_version, platform.target)
        end

        wrapper_prefixes = string.(wrapper_prefixes)
        env_prefixes = string.(env_prefixes)
        binutils_toolchain = BinutilsToolchain(
            platform,
            get_vendor(vendor, platform);
            wrapper_prefixes,
            env_prefixes,
            use_ccache,
            gcc_version,
            binutils_version,
        )

        cache_key = string(
            triplet(platform),
            lock_microarchitecture ? "true" : "false",
            use_ccache ? "true" : "false",
            compiler_runtime,
            cxx_runtime,
            linker,
            vendor,
            something(gcc_family_version, ""),
            env_prefixes...,
            wrapper_prefixes...,
            extra_cflags...,
            extra_ldflags...,
            extra_libdirs...,
        )
        cache_key = string(
            "CToolchain-",
            bytes2hex(sha1(cache_key))
        )

        return new(
            platform,
            vendor,
            deps,
            wrapper_prefixes,
            env_prefixes,
            lock_microarchitecture,
            use_ccache,
            compiler_runtime,
            cxx_runtime,
            linker,
            string.(extra_cflags),
            string.(extra_ldflags),
            string.(extra_libdirs),
            cache_key,
            binutils_toolchain,
        )
    end
end

cache_key(toolchain::CToolchain) = toolchain.cache_key
function get_vendor(vendor::Symbol, platform::AbstractPlatform)
    clang_default(p) = os(target_if_crossplatform(p)) ∈ ("macos", "freebsd") ||
                       uses_msan(target_if_crossplatform(p))
    if vendor == :auto
        if clang_default(platform)
            return :clang
        else
            return :gcc
        end
    end
    if vendor == :bootstrap
        if clang_default(platform)
            return :clang_bootstrap
        else
            return :gcc_bootstrap
        end
    end
    return vendor
end
get_vendor(toolchain) = get_vendor(toolchain.vendor, toolchain.platform)

# This one only returns `gcc` or `clang`, no `bootstrap` distinction.
function get_simple_vendor(vendor::Symbol)
    if vendor == :clang_bootstrap
        return "clang"
    elseif vendor == :gcc_bootstrap
        return "gcc"
    else
        return string(vendor)
    end
end
get_simple_vendor(toolchain) = get_simple_vendor(get_vendor(toolchain))


function auto_chooser(criteria, val, platform, choices)
    if val == :auto
        if criteria(platform)
            return choices[1]
        else
            return choices[2]
        end
    end
    return val
end

function get_compiler_runtime(runtime::Symbol, platform::AbstractPlatform)
    compiler_rt_default(p) = os(target_if_crossplatform(p)) ∈ ("macos", "freebsd")
    return auto_chooser(compiler_rt_default, runtime, platform, (:compiler_rt, :libgcc))
end
get_compiler_runtime(ct::CToolchain) = get_compiler_runtime(ct.compiler_runtime, ct.platform)
function get_compiler_runtime_str(x)
    compiler_runtime = get_compiler_runtime(x)
    if compiler_runtime == :compiler_rt
        return "compiler-rt"
    elseif compiler_runtime == :libgcc
        return "libgcc"
    else
        throw(ArgumentError("Unknown compiler runtime '$(compiler_runtime)'"))
    end
end


function get_cxx_runtime(runtime::Symbol, platform::AbstractPlatform)
    # Lets a sanitized build of a C++ runtime link its configure checks before any
    # sanitized C++ runtime exists; the libraries it builds don't link against it.
    runtime == :unsanitized_libstdcxx && return :libstdcxx
    libcxx_default(p) = os(target_if_crossplatform(p)) ∈ ("macos", "freebsd")
    return auto_chooser(libcxx_default, runtime, platform, (:libcxx, :libstdcxx))
end
get_cxx_runtime(ct::CToolchain) = get_cxx_runtime(ct.cxx_runtime, ct.platform)
function get_cxx_runtime_str(args...)
    cxx_runtime = string(get_cxx_runtime(args...))
    return replace(cxx_runtime, r"xx$" => "++")
end

"""
    get_unwindlib_str(toolchain::CToolchain)

The `--unwindlib` that clang should link with, or `nothing` to leave clang's choice.

On Linux, clang links no unwinder at all alongside `--rtlib=compiler-rt`, but
static glibc, libstdc++ and libc++abi all call `_Unwind_*`.  We pick the unwinder
that the C++ runtime was built against: libgcc's for libstdc++ (whose
`_Unwind_*@GCC_3.0` references only `libgcc_s` satisfies) and LLVM's libunwind
for libc++.
"""
function get_unwindlib_str(toolchain::CToolchain)
    if os(target_if_crossplatform(toolchain.platform)) != "linux" || get_compiler_runtime(toolchain) != :compiler_rt
        return nothing
    end
    return get_cxx_runtime(toolchain) == :libstdcxx ? "libgcc" : "libunwind"
end


"""
    get_linker(linker::Symbol, vendor::Symbol, platform::AbstractPlatform)

The linker (`:ld` or `:lld`) that a toolchain from `vendor` links with for `platform`.
`:auto` picks `:lld` for clang, whose builds ship it, and `:ld` for GCC.  On riscv64,
`:auto` picks `:ld` for clang too: our LLVM 17 `lld` doesn't support the
`R_RISCV_SET_ULEB128`/`R_RISCV_SUB_ULEB128` relocations in GCC-built objects such as
glibc's `libc.a`.
"""
function get_linker(linker::Symbol, vendor::Symbol, platform::AbstractPlatform)
    lld_default(p) = vendor ∈ (:clang, :clang_bootstrap) && arch(target_if_crossplatform(p)) != "riscv64"
    return auto_chooser(lld_default, linker, platform, (:lld, :ld))
end
get_linker(ct::CToolchain) = get_linker(ct.linker, get_vendor(ct), ct.platform)


"""
    uses_gcc_family(vendor::Symbol, platform::CrossPlatform, compiler_runtime, cxx_runtime)

Whether a `CToolchain` with these settings installs the GCC family JLLs (see
`GCC_FAMILY_JLLS`): GCC itself does, and clang does for `libgcc` or `libstdc++`.  The
bootstrap GCC ships its own runtime libraries.
"""
function uses_gcc_family(vendor::Symbol, platform::CrossPlatform, compiler_runtime, cxx_runtime)
    vendor == :gcc && return true
    vendor ∈ (:clang, :clang_bootstrap) || return false
    return get_compiler_runtime(compiler_runtime, platform) == :libgcc ||
           get_cxx_runtime(cxx_runtime, platform) == :libstdcxx
end

"""
    select_gcc_family(gcc_version, target::AbstractPlatform)

The `VersionSpec` that a `CToolchain`'s GCC family JLLs (see `GCC_FAMILY_JLLS`) are
installed at, from its `gcc_version` (see `gcc_version_candidates()`): the first candidate
that matches a major version in `GCC_MAJOR_VERSIONS` with builds for `target`, narrowed to
the newest such major version.  Falling back past the first of a list of candidates logs a
warning; an error lists why each candidate failed.
"""
function select_gcc_family(gcc_version, target::AbstractPlatform)
    candidates = gcc_version_candidates(gcc_version)
    known = available_gcc_majors()
    supported = available_gcc_majors(target)
    problems = String[]
    for (idx, spec) in enumerate(candidates)
        majors = filter(m -> !isempty(intersect(spec, VersionSpec(string(m)))), known)
        if isempty(majors)
            push!(problems, "GCC $(spec) is not available (`GCC_MAJOR_VERSIONS` lists GCC $(join(known, ", ")))")
            continue
        end
        majors = filter(in(supported), majors)
        if isempty(majors)
            push!(problems, "GCC $(spec) has no build for $(triplet(target))")
            continue
        end
        major = maximum(majors)
        if idx > 1 && gcc_version !== nothing
            @warn("Preferred GCC version unavailable for $(triplet(target)); using GCC $(major)",
                  preferred=string(first(candidates)), problems=join(problems, "; "),
                  _id=Symbol(triplet(target), major), maxlog=1)
        end
        return intersect(spec, VersionSpec(string(major)))
    end
    throw(ArgumentError("No GCC version satisfies `gcc_version = $(repr(gcc_version))` for $(triplet(target)): $(join(problems, "; "))"))
end

function jll_source_selection(vendor::Symbol, platform::CrossPlatform,
                              gcc_family_spec::Union{Nothing,VersionSpec},
                              llvm_version,
                              glibc_version,
                              use_ccache,
                              compiler_runtime,
                              cxx_runtime)
    # Collect our JLLSource objects for all of our compiler pieces:
    deps = JLLSource[]

    # The GCC family JLLs below are all installed at `gcc_family_spec`, and only when it is
    # given (see `select_gcc_family()`).
    gcc_family_spec = something(gcc_family_spec, VersionSpec())

    # The macOS SDK and LLVM toolchain JLLs exist only for the SDK's `os_version`, and the
    # GCC JLLs only for the architecture's default deployment target (see
    # `macos_sdk_platform()` and `macos_gcc_platform()`).  Both serve every deployment
    # target up to the SDK's; this throws for newer ones.
    gcc_jll_platform = platform
    if Sys.isapple(platform.target)
        macos_target_kernel_version(platform.target)
        gcc_jll_platform = macos_gcc_platform(platform)
        platform = macos_sdk_platform(platform)
    end

    # The sysroots and runtime libraries below are installed for `platform.target`.  The
    # C++ runtimes handle user data, so a target with a strict tag (see
    # `BinaryBuilderSources.strict_tags`, e.g. `x86_64-linux-gnu-sanitize+memory_retval`) needs
    # them built for that platform.  The libc, crt objects, support libraries and
    # compiler-rt are `exempt_from_strict_tags`: the sanitizer runtime intercepts libc,
    # crt objects run before it initializes, and it cannot instrument itself.  (The
    # compilers themselves are installed for the `CrossPlatform`, where the target's tags
    # are prefixed with `target_` and so aren't strict.)
    sysroot_path = joinpath(get_simple_vendor(vendor), toolchain_jll_triplet(platform.target))

    if libc(platform.target) == "glibc"

        libc_jlls = [JLLSource(
            "Glibc_jll",
            platform.target;
            uuid=Base.UUID("452aa2e7-e185-58db-8ff9-d3c1fa4bc997"),
            # TODO: Should we encode this in the platform object somehow?
            version=glibc_jll_versionspec(glibc_version),
            exempt_from_strict_tags=true,
            # This glibc is the one that gets embedded within GCC and it's for the target
            target=sysroot_path,
        )]
    elseif libc(platform.target) == "musl"
        libc_jlls = [JLLSource(
            "Musl_jll",
            platform.target;
            uuid=Base.UUID("3490aa6f-05e0-5d3a-9648-5b0c647c155f"),
            version=v"1.2.7",
            target=sysroot_path,
        )]
    elseif os(platform.target) == "macos"
        libc_jlls = [JLLSource(
            "macOSSDK_jll",
            platform.target;
            uuid=Base.UUID("52f8e75f-aed1-5264-b4c9-b8da5a6d5365"),
            version=v"11.1.1",
            target=sysroot_path,
        )]
    elseif os(platform.target) == "windows"
        libc_jlls = [JLLSource(
            "Mingw_jll",
            platform.target;
            uuid=Base.UUID("2d94bacf-4d71-535d-a47c-45e808015115"),
            version=v"11.0.1",
            target=sysroot_path,
        )]
    elseif os(platform.target) == "freebsd"
        freebsd_sdk_jll = JLLSource(
            "FreeBSDSysroot_jll",
            platform.target;
            uuid=Base.UUID("671a10c0-f9bf-59ae-b52a-dff4adda89ae"),
            version=v"14.1.2",
            target=sysroot_path,
        )
        libc_jlls = [freebsd_sdk_jll]
    else
        error("Unknown libc for $(triplet(platform.target))")
    end

    # Both GCC and Clang can use the GCC support libraries
    gcc_support_libraries_jll = JLLSource(
        "GCC_support_libraries_jll",
        gcc_jll_platform.target;
        uuid=Base.UUID("465c4c53-7f13-5720-b733-07d6cbd50c3b"),
        version=gcc_family_spec,
        exempt_from_strict_tags=true,
        target=get_simple_vendor(vendor),
    )
    gcc_crt_objects_jll = JLLSource(
        "GCC_crt_objects_jll",
        gcc_jll_platform.target;
        uuid=Base.UUID("7bc14925-bf4e-535d-80f2-90698dc22d13"),
        version=gcc_family_spec,
        exempt_from_strict_tags=true,
        target=get_simple_vendor(vendor),
    )
    gcc_support_libs = [gcc_support_libraries_jll, gcc_crt_objects_jll]

    # The x86_64-linux-gnu build also carries the MemorySanitizer runtime, which
    # sanitize+memory_retval and sanitize+memory_retval_origins targets link against.
    # On macOS, LLVMCompilerRT_jll's x86_64 runtimes are built for macOS 10.7, and aarch64
    # macOS starts at darwin 20, so its build serves every deployment target.
    compiler_rt_libs = [
        JLLSource(
            "LLVMCompilerRT_jll",
            platform.target;
            uuid=Base.UUID("4e17d02c-6bf5-513e-be62-445f41c75a11"),
            repo=Pkg.Types.GitRepo(
                rev=pinned_rev("LLVMCompilerRT_jll", "bb2/GCCBootstrap-x86_64-linux-gnu"),
                source="https://github.com/staticfloat/LLVMCompilerRT_jll.jl",
            ),
            version=v"17.0.7",
            # The sanitizer runtimes are bundled with the plain triplet's build
            exempt_from_strict_tags=true,
            # TODO: This should be more automatic!
            target="clang/lib/clang/17",
        )
    ]
    libstdcxx_libs = [
        JLLSource(
            "LibStdCxx_jll",
            gcc_jll_platform.target;
            uuid=Base.UUID("476790bb-718c-51bf-8f54-ac0345b4adaf"),
            version=gcc_family_spec,
            exempt_from_strict_tags=cxx_runtime == :unsanitized_libstdcxx,
            target=get_simple_vendor(vendor),
        ),
    ]
    libcxx_libs = [
        JLLSource(
            "LLVMLibcxx_jll",
            platform.target;
            uuid=Base.UUID("899a7460-a157-599b-96c7-ccb58ef9beb5"),
            repo=Pkg.Types.GitRepo(
                rev=pinned_rev("LLVMLibcxx_jll", "bb2/GCCBootstrap-x86_64-linux-gnu"),
                source="https://github.com/staticfloat/LLVMLibcxx_jll.jl",
            ),
            version=v"17.0.1",
            target=joinpath(sysroot_path, "usr"),
        ),
        JLLSource(
            "LLVMLibunwind_jll",
            platform.target;
            uuid=Base.UUID("871c935c-5660-55ad-bb68-d1283357316b"),
            repo=Pkg.Types.GitRepo(
                rev=pinned_rev("LLVMLibunwind_jll", "bb2/GCCBootstrap-x86_64-linux-gnu"),
                source="https://github.com/staticfloat/LLVMLibunwind_jll.jl",
            ),
            version=v"17.0.1",
            target=joinpath(sysroot_path, "usr"),
        ),
    ]

    clang_bootstrap_jlls = [
        JLLSource(
            "LLVMBootstrap_Clang_jll",
            platform;
            uuid=Base.UUID("b81fd3a9-9257-59d0-818a-b16b9f1e1eb9"),
            version=v"17.0.0",
            target=get_simple_vendor(vendor),
        ),
        JLLSource(
            "LLVMBootstrap_libLLVM_jll",
            platform;
            uuid=Base.UUID("de72bca2-3cdf-50cb-9084-6e985cd8d9f3"),
            version=v"17.0.0",
            target=get_simple_vendor(vendor),
        ),
    ]

    # Same story here, but for `:gcc` on macOS
    clang_jlls = [
        JLLSource(
            "Clang_jll",
            platform;
            repo=Pkg.Types.GitRepo(
                rev=pinned_rev("Clang_jll", "bb2/GCCBootstrap-x86_64-linux-gnu"),
                source="https://github.com/staticfloat/Clang_jll.jl",
            ),
            version=v"17.0.7",
            target=get_simple_vendor(vendor),
        ),
        JLLSource(
            "libLLVM_jll",
            platform;
            repo=Pkg.Types.GitRepo(
                rev=pinned_rev("libLLVM_jll", "bb2/GCCBootstrap-x86_64-linux-gnu"),
                source="https://github.com/staticfloat/libLLVM_jll.jl",
            ),
            version=v"17.0.7",
            target=get_simple_vendor(vendor),
        ),
    ]

    # If we're asking for a bootstrap toolchain, give just that and nothing else,
    # which is why we `return` from within here.
    if vendor == :gcc_bootstrap
        if Sys.isapple(platform.target) || Sys.isbsd(platform.target)
            # Darwin and FreeBSD use clang natively and aren't supported by
            # crosstool-ng, so we manually cobble together a GCCBootstrap-like build here:
            append!(deps, [
                JLLSource(
                    "GCCBootstrapManual_jll",
                    gcc_jll_platform;
                    uuid = Base.UUID("f60369a9-3442-5217-af1b-bf3786f10eba"),
                    version=v"14.2.1",
                    target="gcc",
                ),
                libc_jlls...,
            ])
        else
            push!(deps, JLLSource(
                "GCCBootstrap_jll",
                platform;
                uuid=Base.UUID("7627cfbf-f290-59f7-b5e8-595c7b62b918"),
                version=v"14.2.0",
                target="gcc",
            ))
        end
        return deps
    end

    if os(platform.target) == "linux"
        # Linux builds require the kernel headers for the target platform
        push!(deps, JLLSource(
            "LinuxKernelHeaders_jll",
            platform.target;
            uuid=Base.UUID("d754bdc3-4c87-55c0-a004-f56830624a1e"),
            version=v"6.9.1",
            exempt_from_strict_tags=true,
            # LinuxKernelHeaders gets installed into `<prefix>/<triplet>/usr`
            target=joinpath(sysroot_path, "usr"),
        ))
    end

    # Always include the libc
    append!(deps, libc_jlls)

    if vendor == :gcc
        # Include GCC
        # These are compilers, so they take in the full cross platform.
        append!(deps, [
            JLLSource(
                "GCC_jll",
                gcc_jll_platform;
                uuid=GCC_JLL_UUID,
                version=gcc_family_spec,
                target="gcc",
            ),
            # The programs the driver runs to link and for LTO (`collect2`, `lto1`, ...)
            JLLSource(
                "GCC_link_tools_jll",
                gcc_jll_platform;
                uuid=GCC_LINK_TOOLS_JLL_UUID,
                version=gcc_family_spec,
                target="gcc",
            ),
            gcc_support_libs...,
            libstdcxx_libs...,
        ])
    elseif vendor == :clang || vendor == :clang_bootstrap
        if vendor == :clang
            append!(deps, [
                clang_jlls...,
            ])
        else
            append!(deps, [
                clang_bootstrap_jlls...,
            ])
        end
        comp_runtime = get_compiler_runtime(compiler_runtime, platform)
        cxx_runtime = get_cxx_runtime(cxx_runtime, platform)

        # Clang always gets GCC's `libgcc_s`, whatever its runtimes: the one Julia ships is
        # GCC's, GCC-built libraries need symbols that other `libgcc_s` builds lack (e.g.
        # `__cpu_model@GCC_4.8.0`), and on FreeBSD clang links `-lgcc_s` even with
        # `--rtlib=compiler-rt`, while the sysroot ships none.
        push!(deps, gcc_support_libraries_jll)

        # libstdc++ depends on libgcc, we don't support the libstdc++ on top of compiler-rt right now.
        if comp_runtime == :libgcc || cxx_runtime == :libstdcxx
            push!(deps, gcc_crt_objects_jll)
        end

        if comp_runtime == :compiler_rt || sanitize(platform.target) !== nothing
            append!(deps, compiler_rt_libs)
        end
        if cxx_runtime == :libstdcxx
            append!(deps, libstdcxx_libs)
        end
        if cxx_runtime == :libcxx
            # We don't add these on macOS because the SDK actually comes with these libraries available.
            # We still build them for completeness, and in the event that we actually want to use newer
            # libraries, although I'm not sure why we would want that.
            if os(platform.target) != "macos"
                append!(deps, libcxx_libs)
            end
        end
    else
        throw(ArgumentError("Invalid vendor '$(vendor)'!"))
    end

    return deps
end

function Base.show(io::IO, toolchain::CToolchain)
    println(io, "CToolchain ($(toolchain.platform))")
    for dep in toolchain.deps
        println(io, " - $(dep.package.name[1:end-4]) v$(dep.package.version)")
    end
end

"""
    gcc_runtime_libdir(target::AbstractPlatform)

The directory, relative to an installation of the GCC JLLs, of its target runtime libraries
(`libgcc_s`, `libgfortran`, ...): `<triplet>/lib64` on 64-bit Linux apart from riscv64,
`<triplet>/lib` everywhere else, where `<triplet>` is `gcc_jll_triplet(target)`.
"""
function gcc_runtime_libdir(target::AbstractPlatform)
    lib64 = Sys.islinux(target) && nbits(target) == 64 && arch(target) != "riscv64"
    return joinpath(gcc_jll_triplet(target), lib64 ? "lib64" : "lib")
end

"""
    clang_libdir(target::AbstractPlatform)

A library directory, relative to the deployment prefix, that a Clang `CToolchain`'s
`clang` searches without being told to: `usr/lib` of its sysroot
(`clang/<triplet>`), or the MinGW `<triplet>/lib` under its sysroot (`clang/`) for Windows.
"""
function clang_libdir(target::AbstractPlatform)
    return joinpath("clang", toolchain_jll_triplet(target), Sys.iswindows(target) ? "lib" : "usr/lib")
end

function get_jll(deps::Vector{JLLSource}, name::String)
    for jll in deps
        if jll.package.name == name
            return jll
        end
    end
    return nothing
end
get_jll(toolchain, name::String) = get_jll(toolchain.deps, name)

function toolchain_sources(toolchain::CToolchain; build_sandbox_prefix::Union{Nothing,String} = nothing)
    sources = AbstractSource[]

    installing_jll(name) = get_jll(toolchain, name) !== nothing
    # Create a `GeneratedSource` that, at `prepare()` time, will JIT out
    # our compiler wrappers.  We store it with a cache key that is sensitive
    # to basically all inputs, so that it can be cached.
    push!(sources, CachedGeneratedSource(cache_key(toolchain); target="wrappers") do out_dir
        if installing_jll("GCC_jll") || installing_jll("GCCBootstrap_jll") || installing_jll("GCCBootstrapManual_jll")
            gcc_wrappers(toolchain, out_dir)
        end
        if installing_jll("Clang_jll") || installing_jll("LLVMBootstrap_Clang_jll")
            clang_wrappers(toolchain, out_dir)
        end
        pkg_config_wrappers(toolchain, out_dir)
    end)

    append!(sources, toolchain_sources(toolchain.binutils_toolchain; build_sandbox_prefix))
    append!(sources, toolchain.deps)
    return sources
end

function toolchain_env(toolchain::CToolchain, deployed_prefix::String;
                       build_sandbox_prefix::Union{Nothing,String} = nothing)
    env = Dict{String,String}()

    insert_PATH!(env, :PRE, [
        joinpath(deployed_prefix, "wrappers"),
        joinpath(deployed_prefix, get_simple_vendor(toolchain), "bin")
    ])

    function set_envvars(envvar_prefix::String, tool_prefix::String)
        env["$(envvar_prefix)CC"] = "$(tool_prefix)cc"
        env["$(envvar_prefix)CXX"] = "$(tool_prefix)c++"
        env["$(envvar_prefix)CPP"] = "$(tool_prefix)cpp"
        env["$(envvar_prefix)CC_TARGET"] = triplet(gcc_platform(toolchain.platform.target))
        env["$(envvar_prefix)PKG_CONFIG"] = "$(tool_prefix)pkg-config"
    end

    # We can have multiple wrapper prefixes, we always use the longest one
    # as that's typically the most specific.
    wrapper_prefixes = replace.(toolchain.wrapper_prefixes, ("\${triplet}" => triplet(gcc_platform(toolchain.platform.target)),))
    wrapper_prefix = wrapper_prefixes[argmax(length.(wrapper_prefixes))]
    for env_prefix in toolchain.env_prefixes
        set_envvars(env_prefix, wrapper_prefix)
    end

    # Merge in Binutils environment variables
    merge!(env, toolchain_env(toolchain.binutils_toolchain, deployed_prefix; build_sandbox_prefix))
    return env
end

function platform(toolchain::CToolchain)
    return toolchain.platform
end



"""
    pkg_config_wrappers(toolchain, dir)

Generates `pkg-config` wrappers (e.g. `x86_64-linux-gnu-pkg-config`, the name
autoconf's `PKG_PROG_PKG_CONFIG` looks for first when cross-compiling) that run
our own `pkgconf` with its search path set to exactly the `pkgconfig` directories
belonging to `toolchain.extra_libdirs` (`<dir>/pkgconfig`, `<dir>/../share/pkgconfig` and
`<dir>/../libdata/pkgconfig`, where Meson installs `.pc` files on FreeBSD).
`pkgconf` is installed off of `PATH`, so a bare `pkg-config` always means the
wrapper for the default target.  `PKG_CONFIG_PATH` is left alone, so that build
scripts can still prepend their own directories.  The system include and library
directory lists are emptied so that `-I`/`-L` flags pointing into the target
prefix are always printed; consumers like CMake's `FindPkgConfig` need them.
`PKG_CONFIG_SYSROOT_DIR` is not set, as the `.pc` files we install are
relocatable (`prefix=\${pcfiledir}/../..`) and already resolve to absolute
paths within the build environment.
"""
function pkg_config_wrappers(toolchain::CToolchain, dir::String)
    libdir = join([
        dir
        for libdir in toolchain.extra_libdirs
        for dir in (joinpath(libdir, "pkgconfig"),
                    joinpath(dirname(libdir), "share", "pkgconfig"),
                    joinpath(dirname(libdir), "libdata", "pkgconfig"))
    ], ":")
    for wrapper_prefix in toolchain.wrapper_prefixes
        name = string(replace(wrapper_prefix, "\${triplet}" => triplet(gcc_platform(toolchain.platform.target))), "pkg-config")
        compiler_wrapper(joinpath(dir, name), "\$(dirname \"\${WRAPPER_DIR}\")/pkgconf/bin/pkgconf") do io
            println(io, """
            export PKG_CONFIG_LIBDIR="$(libdir)"
            export PKG_CONFIG_SYSTEM_INCLUDE_PATH=""
            export PKG_CONFIG_SYSTEM_LIBRARY_PATH=""
            """)
        end
    end
end

"""
    compile_flagmatch(f, io)

Convenience function for CToolchain wrappers, using `flagmatch()` to match
only when a compiler invocation is performing compilation.  As of this
writing, this only excludes the case where `clang` has been invoked as an
assembler via the `-x assembler` flag.
"""
function compile_flagmatch(f::Function, io::IO)
    flagmatch(f, io, [!flag"-x assembler", !flag"-v"])
end

"""
    link_flagmatch(f, io)

Convenience function for CToolchain wrappers, using `flagmatch()` to match
only when a compiler invocation is performing linking.  This excludes the cases
where the compiler has been invoked to preprocess, compile without linking, act
as an assembler, etc...
"""
function link_flagmatch(f::Function, io::IO)
    flagmatch(f, io, [!flag"-c", !flag"-S", !flag"-E", !flag"-M", !flag"-MM", !flag"-fsyntax-only", !flag"-x assembler", !flag"-v"r])
end


# Helper function to make many tool wrappers at once
# `tool` is the name that we export, (which will be prefixed by
# our target triplet) e.g. `ar`.  `tool_target` is the name of
# the wrapped executable (e.g. `llvm-ar`).
function make_tool_wrappers(toolchain, output_dir, tool, tool_target;
                            wrapper::Function = identity,
                            post_func::Function = identity,
                            toolchain_prefix::String = "\$(dirname \"\${WRAPPER_DIR}\")")
    for wrapper_prefix in toolchain.wrapper_prefixes
        tool_prefixed = string(replace(wrapper_prefix, "\${triplet}" => triplet(gcc_platform(toolchain.platform.target))), tool)
        compiler_wrapper(wrapper,
            post_func,
            joinpath(output_dir, "$(tool_prefixed)"),
            "$(toolchain_prefix)/bin/$(tool_target)"
        )
    end
end

"""
    add_microarchitectural_flags(io, toolchain)

Insert into your compiler wrapper definition near the top to error out if the user
supplies a `-march` flag when `lock_microarchitecture` has been set to `true`.
If compiling, also inserts a `-march` flag to set the microarchitectural level
the toolchain is locked to.  For more details, see `expand_microarchitectures()`.
"""
function add_microarchitectural_flags(io, toolchain)
    # Fail out noisily if `-march` is set, but we're locking microarchitectures.
    if toolchain.lock_microarchitecture
        # Don't do the `-march` check if we're being invoked with `-integrated-as`
        # which only happens when `as` invokes `clang`, targeting macOS
        flagmatch(io, [!flag"-integrated-as", flag"-march=.*"r]) do io
            println(io, """
            echo "BinaryBuilder: Cannot force an architecture via -march (check lock_microarchitecture setting)" >&2
            exit 1
            """)
        end

        # Also insert `-march=foo` where `foo` is defined by the microarchitectural level of `p`.
        compile_flagmatch(io) do io
            march_flags = get_march_flags(
                arch(toolchain.platform.target),
                march(toolchain.platform.target),
                get_simple_vendor(toolchain),
            )
            append_flags(io, :PRE, march_flags)
        end
    end
end

"""
    add_cxxabi_flags(io, toolchain)

Insert into your compiler wrapper definition so that when using `libstdc++` as the
backing C++ runtime, the correct cxx11 string ABI is used.  This will forcibly
insert `-D_GLIBCXX_USE_CXX11_ABI=[1|0]` arguments to the compiler.  For more
details, see `expand_cxxstring_abis()`.
"""
function add_cxxabi_flags(io, toolchain)
    if get_cxx_runtime(toolchain) == :libstdcxx
        compile_flagmatch(io) do io
            # Force proper cxx11 string ABI usage, if it is set at all
            if cxxstring_abi(toolchain.platform.target) == "cxx11"
                append_flags(io, :PRE, "-D_GLIBCXX_USE_CXX11_ABI=1")
            elseif cxxstring_abi(toolchain.platform.target) == "cxx03"
                append_flags(io, :PRE, "-D_GLIBCXX_USE_CXX11_ABI=0")
            end
        end
    end
end

"""
    add_unwind_table_flags(io, toolchain, gcc_version)

GCC on aarch64 Linux emits `.eh_frame` unwind tables by default only since
GCC 8.  Without them, unwinders fall back to slower heuristics and may lose
frames when profiling, so for older GCC versions we add
`-fasynchronous-unwind-tables` when compiling.  It is placed in the `PRE` flags
so that a `-fno-asynchronous-unwind-tables` passed by the user still wins.
"""
function add_unwind_table_flags(io, toolchain, gcc_version::VersionNumber)
    p = toolchain.platform.target
    if arch(p) == "aarch64" && Sys.islinux(p) && gcc_version < v"8"
        compile_flagmatch(io) do io
            append_flags(io, :PRE, "-fasynchronous-unwind-tables")
        end
    end
end

"""
    add_user_flags(io, toolchain)

The user can insert "extra" CFLAGS, LDFLAGS and library directories that they
want our CToolchain to use; this adds them to the relevant PRE and POST flag
lists.  The `-rpath-link` flags for the library directories are added
separately, by `add_rpath_link_flags()`.
"""
function add_user_flags(io, toolchain)
    compile_flagmatch(io) do io
        # Add any extra CFLAGS the user has requested of us
        append_flags(io, :PRE, toolchain.extra_cflags)
    end
    link_flagmatch(io) do io
        # Add any extra linker flags that the user has requested of us
        append_flags(io, :POST, toolchain.extra_ldflags)
        if !isempty(toolchain.extra_libdirs)
            append_flags(io, :POST, ["-L$(dir)" for dir in toolchain.extra_libdirs])
        end
    end
end

"""
    add_gcc_libdir_flags(io, p, toolchain_prefix)

Add the compiler's own library directory before all others, so that we don't accidentally
link against e.g. the `libstdc++` from `CompilerSupportLibraries_jll` in `\${libdir}`.
This only applies to ELF targets.
"""
function add_gcc_libdir_flags(io, p, toolchain_prefix)
    if Sys.islinux(p) || Sys.isfreebsd(p)
        libdir = "$(toolchain_prefix)/$(gcc_runtime_libdir(p))"
        link_flagmatch(io) do io
            append_flags(io, :PRE, ["-L$(libdir)", "-Wl,-rpath-link,$(libdir)"])
        end
    end
end

"""
    add_build_id_flags(io, p)

Add a build ID to libraries and executables, which debuggers use to find the matching
debug info.  Does nothing on macOS, where the linker adds a UUID instead.
"""
function add_build_id_flags(io, p)
    Sys.isapple(p) && return
    # `lld` doesn't use SHA1 by default, and can't select the algorithm on Windows
    build_id = Sys.iswindows(p) ? "-Wl,--build-id" : "-Wl,--build-id=sha1"
    link_flagmatch(io) do io
        # Skip `-r`, since its output gets linked again
        flagmatch(io, [!flag"-r"]) do io
            append_flags(io, :PRE, build_id)
        end
    end
end

"""
    add_rpath_link_flags(io, toolchain)

ELF linkers look for the dependencies (`DT_NEEDED` entries) of the shared
libraries being linked in `-rpath-link` directories, not in `-L` ones, and
cross linkers have no other way to find them.  This adds each of the
toolchain's `extra_libdirs` as an `-rpath-link` directory on ELF targets, so
that linking against e.g. `libxml2.so` finds the `libz.so.1` next to it.
Wrappers call this after adding the compiler's own library directories, so
that those keep precedence, e.g. over `CompilerSupportLibraries_jll` copies of
`libstdc++.so.6` in a dependency prefix.
"""
function add_rpath_link_flags(io, toolchain)
    p = toolchain.platform.target
    if (Sys.islinux(p) || Sys.isfreebsd(p)) && !isempty(toolchain.extra_libdirs)
        link_flagmatch(io) do io
            append_flags(io, :POST, ["-Wl,-rpath-link,$(dir)" for dir in toolchain.extra_libdirs])
        end
    end
end

"""
    add_macos_flags(io, toolchain)

This adds `-mmacosx-version-min` flags for the macOS version given by
`macos_target_kernel_version()`, i.e. the target's `os_version` tag or the
per-architecture default deployment target if the triplet has no such tag.
This method also adds some compiler-flag-based workarounds for GCC brokenness.
"""
function add_macos_flags(io, toolchain)
    if Sys.isapple(toolchain.platform.target)
        kernel_ver = macos_target_kernel_version(toolchain.platform.target)
        macos_ver = macos_version(kernel_ver)

        compile_flagmatch(io) do io
            # Simulate some of the `__OSX_AVAILABLE()` macro usage that is broken in GCC
            if get_simple_vendor(toolchain) == "gcc"
                if kernel_ver < v"16"
                    # Disable usage of `clock_gettime()`
                    append_flags(io, :PRE, "-D_DARWIN_FEATURE_CLOCK_GETTIME=0")
                end
            end

            # Always compile for a particular minimum macOS version
            append_flags(io, :PRE, "-mmacosx-version-min=$(macos_ver)")
        end

        link_flagmatch(io) do io
            # When we use `install_name_tool` to alter dylib IDs and whatnot, we need
            # to have extra space in the MachO headers so we can expand names, if necessary.
            append_flags(io, :POST, "-Wl,-headerpad_max_install_names")
        end
    end
end

"""
    gcc_wrappers(toolchain::CToolchain, dir::String)

Generate wrapper scripts (using `compiler_wrapper()`) into `dir` to launch
tools like `gcc`, `g++`, etc... from `GCC_jll` with appropriate flags
interposed.  Typically only generates wrappers with target triplets suffixed,
however if `toolchain.default_ctoolchain` is set, also generates the generic
wrapper names `cc`, `gcc`, `c++`, etc...
"""
function gcc_wrappers(toolchain::CToolchain, dir::String)
    p = toolchain.platform.target
    toolchain_prefix = "\$(dirname \"\${WRAPPER_DIR}\")/gcc"
    gcc_version = something(toolchain.binutils_toolchain.gcc_version, v"0")

    function _gcc_wrapper(io)
        add_microarchitectural_flags(io, toolchain)
        add_cxxabi_flags(io, toolchain)
        add_unwind_table_flags(io, toolchain, gcc_version)
        add_user_flags(io, toolchain)
        add_macos_flags(io, toolchain)

        add_gcc_libdir_flags(io, p, toolchain_prefix)
        add_build_id_flags(io, p)

        if Sys.isapple(p)
            # The SDK is installed under the triplet of the SDK's JLLs, which may differ
            # from the one GCC looks for its sysroot under (see `macos_gcc_platform()`).
            # GCC passes the sysroot on to `ld` as `-syslibroot`.
            append_flags(io, :PRE, "--sysroot=$(toolchain_prefix)/$(toolchain_jll_triplet(p))")

            # Older GCC versions need the syslibroot specified directly
            if gcc_version.major in (4, 5)
                append_flags(io, :PRE, "-Wl,-syslibroot,$(toolchain_prefix)/$(gcc_target_triplet(p))")
            end
        end

        # Use hash of arguments to provide the random seed, for increased reproducibility,
        # but only do this if it has not already been specified:
        flagmatch(io, [!flag"-frandom-seed"r]) do io
            append_flags(io, :PRE, "-frandom-seed=0x\${ARGS_HASH}")
        end

        # Add link-time-only flags
        link_flagmatch(io) do io
            # Yes, it does seem that the inclusion of `/lib64` on `powerpc64le` was fixed
            # in GCC 6, broken again in GCC 7, and then fixed again in GCC 8+
            if arch(p) == "powerpc64le" && Sys.islinux(p) && gcc_version.major in (4, 5, 7)
                append_flags(io, :POST, [
                    "-L$(toolchain_prefix)/$(gcc_target_triplet(p))/sys-root/lib64",
                    "-Wl,-rpath-link,$(toolchain_prefix)/$(gcc_target_triplet(p))/sys-root/lib64",
                ])
            end

            # Do not embed timestamps, for reproducibility:
            # https://github.com/JuliaPackaging/BinaryBuilder.jl/issues/1232
            if Sys.iswindows(p)
                append_flags(io, :POST, "-Wl,--no-insert-timestamp")
            end
        end

        add_rpath_link_flags(io, toolchain)
        add_ccache_preamble(io, toolchain)
    end

    # gcc, g++
    gcc_triplet = (get_vendor(toolchain) == :gcc_bootstrap && !Sys.isapple(p)) ? gcc_target_triplet(p) : gcc_jll_triplet(p)
    make_tool_wrappers(toolchain, dir, "gcc", "$(gcc_triplet)-gcc"; wrapper=_gcc_wrapper, toolchain_prefix)
    make_tool_wrappers(toolchain, dir, "g++", "$(gcc_triplet)-g++"; wrapper=_gcc_wrapper, toolchain_prefix)

    if get_vendor(toolchain) ∈ (:gcc, :gcc_bootstrap)
        make_tool_wrappers(toolchain, dir, "cc", "$(gcc_triplet)-gcc"; wrapper=_gcc_wrapper, toolchain_prefix)
        make_tool_wrappers(toolchain, dir, "c++", "$(gcc_triplet)-g++"; wrapper=_gcc_wrapper, toolchain_prefix)
        make_tool_wrappers(toolchain, dir, "cpp", "$(gcc_triplet)-cpp"; wrapper=_gcc_wrapper, toolchain_prefix)
    end
end



"""
    clang_wrappers(toolchain::CToolchain, dir::String)

Generate wrapper scripts (using `compiler_wrapper()`) into `dir` to launch
tools like `gcc`, `g++`, etc... from `GCC_jll` with appropriate flags
interposed.
"""
function clang_wrappers(toolchain::CToolchain, dir::String)
    p = toolchain.platform.target
    # Purposefully not using `gcc_target_triplet()` because we want the distinction between the two arms
    gcc_triplet = triplet(gcc_platform(p))
    jll_triplet = toolchain_jll_triplet(p)
    toolchain_prefix = "\$(dirname \"\${WRAPPER_DIR}\")/clang"

    function _clang_wrapper(io; is_clangxx::Bool = false)
        # Calculate the sysroot.  Annoyingly, clang doesn't find mingw with a triplet-specific sysroot,
        # and it doesn't find glibc _without_ a triplet-specific sysroot.
        clang_sysroot = Sys.iswindows(p) ? "$(toolchain_prefix)" : "$(toolchain_prefix)/$(jll_triplet)"

        # Teach `clang` how to respond to `-print-sysroot`.  This is needed for our CMake scripts.
        flagmatch(io, [flag"-print-sysroot"]) do io
            println(io, "echo \"$(clang_sysroot)\"")
            println(io, "exit 0")
        end

        append_flags(io, :PRE, [
            # Set the `target` for `clang` so it generates the right kind of code
            "--target=$(gcc_triplet)",
            # Set the sysroot so it can find things like glibc, mingw, etc...
            "--sysroot=$(clang_sysroot)",
        ])

        if is_clangxx
            # It's extremely rare, but some packages (such as `libc++` itself) manually set
            # the `--stdlib` flag, so let's let them do their thing.
            flagmatch(io, [!flag"--stdlib=.*"r, !flag"--nostdlib++"]) do io
                append_flags(io, :PRE, [
                    # Set the C++ runtime library, but only in clang++
                    "--stdlib=$(get_cxx_runtime_str(toolchain))",
                ])
            end
        end

        if get_compiler_runtime(toolchain) == :libgcc || get_cxx_runtime(toolchain) == :libstdcxx
            append_flags(io, :PRE, [
                # Set the GCC install dir; this is required on some platforms because
                # our triplet isn't default (e.g. `armv7l` instead of `arm`) so clang can't find it.
                "--gcc-install-dir=\$(compgen -G \"$(toolchain_prefix)/lib/gcc/$(gcc_jll_triplet(p))/*\")",
            ])
        end

        compile_flagmatch(io) do io
            if Sys.iswindows(p) && arch(p) == "i686"
                # Ensure that we're using SJLJ exceptions on 32-bit windows, to match our mingw builds.
                append_flags(io, :PRE, ["-fsjlj-exceptions"])
            end
        end

        link_flagmatch(io) do io
            append_flags(io, :PRE, [
                # Set the runtime library
                "--rtlib=$(get_compiler_runtime_str(toolchain))",
            ])

            unwindlib = get_unwindlib_str(toolchain)
            if unwindlib !== nothing
                flagmatch(io, [!flag"--unwindlib=.*"r]) do io
                    append_flags(io, :PRE, ["--unwindlib=$(unwindlib)"])
                end
            end

            # Link with `lld`, or with `linker = :ld` through the `ld.<triplet>`
            # (`ld64.<triplet>` on macOS) wrapper from our `BinutilsToolchain`, unless the
            # user has chosen a linker themselves.
            #
            # LTO links always go through `lld`: GNU ld needs the `LLVMgold.so` plugin to
            # read LLVM bitcode, which our clang builds don't ship; cctools `ld64` can't
            # read it either (it ignores bitcode objects in a `-shared` link); and clang
            # refuses to pass bitcode to any linker but `lld` on MinGW.
            lld_flags = ["-fuse-ld=lld"]
            if Sys.islinux(p) || Sys.isfreebsd(p)
                # Like GNU ld, accept version scripts that name symbols the link doesn't define
                push!(lld_flags, "-Wl,--undefined-version")
            end
            no_user_linker = [!flag"-fuse-ld=.*"r, !flag"--ld-path=.*"r]
            if get_linker(toolchain) == :lld
                flagmatch(io, no_user_linker) do io
                    append_flags(io, :PRE, lld_flags)
                end
            else
                flagmatch(io, [no_user_linker..., flag"-flto(=.*)?"r]) do io
                    append_flags(io, :PRE, lld_flags)
                end
                flagmatch(io, [no_user_linker..., !flag"-flto(=.*)?"r]) do io
                    append_flags(io, :PRE, ["-fuse-ld=$(gcc_triplet)"])
                end
            end
            if Sys.isapple(p)
                # Tell clang which `ld64` we ship, so that it passes the deployment target
                # and SDK version with `-platform_version`, which both `ld64` and
                # `ld64.lld` take.  Otherwise clang assumes an old `ld64` and passes only
                # `-macosx_version_min`, and `ld64` makes up an SDK version.
                flagmatch(io, [!flag"-mlinker-version=.*"r]) do io
                    append_flags(io, :PRE, ["-mlinker-version=$(cctools_ld64_version)"])
                end
            end

            # Disable timestamps here too, as neither `lld` nor a user-chosen linker
            # goes through our `ld` wrapper.
            if Sys.iswindows(p)
                append_flags(io, :PRE, ["-Wl,--no-insert-timestamp"])

                # Our mingw `libstdc++` and `libgcc_eh` use the posix thread model, so their
                # static archives need `libwinpthread`.  GCC always links it, but clang only
                # does so when asked with `-pthread`.
                flagmatch(io, [flag"-static(-libstdc\+\+)?"r]) do io
                    append_flags(io, :PRE, ["-pthread"])
                end
            end

            # libc++, libc++abi and libunwind call `pthread_*` directly (libstdc++ only
            # references them weakly), and libunwind calls `dladdr()`.  glibc before 2.34
            # keeps those in separate `libpthread` and `libdl` libraries, which clang
            # doesn't link for libc++, and which a user's `-lpthread -ldl` can't supply
            # either, because clang puts its `-lc++` after all user arguments.  A fully
            # static link takes all of `libpthread.a`: pulling in only some of its
            # members, after `libc.a` has already provided its own lowlevellock, defines
            # `__lll_lock_wait_private` twice.
            if libc(p) == "glibc" && ((is_clangxx && get_cxx_runtime(toolchain) == :libcxx) ||
                                      get_compiler_runtime(toolchain) == :compiler_rt)
                flagmatch(io, [flag"-static"]) do io
                    append_flags(io, :PRE, ["-Wl,--whole-archive", "-lpthread", "-ldl", "-Wl,--no-whole-archive"])
                end
                flagmatch(io, [flag"-static-libstdc\+\+"r, !flag"-static"]) do io
                    append_flags(io, :PRE, ["-pthread", "-ldl"])
                end
            end
        end

        if uses_msan(p)
            flagmatch(io, [!flag"-x assembler"]) do io
                # How parameters and return values pass their shadow is part of the ABI
                # between instrumented libraries.  This is the default of clang 16 and
                # later, which Julia's generated code also follows.
                msan_flags = ["-fsanitize=memory", "-fsanitize-memory-param-retval"]
                if sanitize(p) == "memory_retval_origins"
                    append!(msan_flags, ["-fsanitize-memory-track-origins", "-fno-omit-frame-pointer"])
                end
                append_flags(io, :PRE, msan_flags)
            end
            # Sanitized shared libraries leave the `__msan_*` symbols for the loading
            # executable to provide
            flagmatch(io, [flag"-Wl,--no-undefined"]) do io
                append_flags(io, :PRE, ["-Wl,--warn-unresolved-symbols"])
            end
            # `-z defs` is the same check as `--no-undefined`, in the spelling LLVM's
            # CMake build passes for shared libraries
            flagmatch(io, [flag"-Wl,-z,defs"]) do io
                append_flags(io, :PRE, ["-Wl,--warn-unresolved-symbols"])
            end
        end

        # On FreeBSD, clang also needs this to find GCC's `libgcc_s`
        add_gcc_libdir_flags(io, p, toolchain_prefix)
        add_build_id_flags(io, p)
        add_microarchitectural_flags(io, toolchain)
        add_cxxabi_flags(io, toolchain)
        add_user_flags(io, toolchain)
        add_rpath_link_flags(io, toolchain)
        add_macos_flags(io, toolchain)

        # If `ccache` is allowed, sneak `ccache` in as the first argument to `PROG`
        add_ccache_preamble(io, toolchain)
    end

    if Sys.isapple(p)
        function _xcrun_wrapper(io)
            flagmatch(io, [flag"--show-sdk-path"]) do io
                println(io, raw"""
                "${CC}" -print-sysroot
                exit 0
                """)
            end
            flagmatch(io, [flag"--show-sdk-version"]) do io
                println(io, raw"""
                echo "${MACOSX_DEPLOYMENT_TARGET}"
                exit 0
                """)
            end
        end
        make_tool_wrappers(toolchain, dir, "xcrun", "exec"; wrapper=_xcrun_wrapper, toolchain_prefix)
    end

    make_tool_wrappers(toolchain, dir, "clang", "clang"; wrapper=_clang_wrapper, toolchain_prefix)
    make_tool_wrappers(toolchain, dir, "clang++", "clang++"; wrapper=io -> _clang_wrapper(io; is_clangxx = true), toolchain_prefix)
    make_tool_wrappers(toolchain, dir, "clang-scan-deps", "clang-scan-deps"; toolchain_prefix)
    if get_vendor(toolchain) ∈ (:clang, :clang_bootstrap)
        make_tool_wrappers(toolchain, dir, "cc", "clang"; wrapper=_clang_wrapper, toolchain_prefix)
        make_tool_wrappers(toolchain, dir, "c++", "clang++"; wrapper=io -> _clang_wrapper(io; is_clangxx = true), toolchain_prefix)
        make_tool_wrappers(toolchain, dir, "cpp", "clang-cpp"; wrapper=_clang_wrapper, toolchain_prefix)
    end
end

# Sub off to BinutilsToolchain
supported_platforms(::Type{CToolchain}; experimental::Bool = false) = supported_platforms(BinutilsToolchain; experimental)
