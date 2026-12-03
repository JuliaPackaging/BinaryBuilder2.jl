export FortranToolchain
using Pkg.Types: VersionSpec

"""
    FortranToolchain(platform::CrossPlatform; gfortran_version = nothing, ...)

A GNU Fortran toolchain: `gfortran`, `f77` and `f95` wrappers (each also prefixed with the
target triplet), and the `FC`, `F77` and `F90` environment variables pointing at them.

It is installed under `gfortran/` in the deployment prefix, apart from `CToolchain`'s
`gcc/` or `clang/`, so that its GCC version is independent of the C compiler's.  It
consists of `GFortran_jll` (the `gfortran` driver and the `f951` compiler proper), the GCC
programs of that version that it runs to link (`GCC_link_tools_jll`: `collect2` and the
LTO programs), its target runtime libraries (`LibGFortran_jll`, `GCC_support_libraries_jll`,
`GCC_crt_objects_jll`), and the target's libc and binutils.

So that C compilers link `-lgfortran` too, it also installs symlinks to its `libgfortran`
into the library directories that `CToolchain`'s compilers search (see
`libgfortran_symlinks()`).

`gfortran_version` is a `VersionSpec` (or a string or number that makes one, e.g. `"14"`)
selecting the GFortran release; all the JLLs above follow its `major.minor`.  The default
follows the target's `libgfortran_version` tag, the `libgfortran` ABI that the build
links against: GFortran 6 for libgfortran 3, GFortran 7 for libgfortran 4 and the newest
GFortran for libgfortran 5 or an untagged target.  A `gfortran_version` that disagrees
with the tag is an `ArgumentError`.

`lock_microarchitecture`, `wrapper_prefixes`, `env_prefixes`, `glibc_version`,
`extra_ldflags` and `extra_libdirs` work as in `CToolchain`; `extra_fflags` are added to
every compilation, like `CToolchain`'s `extra_cflags`.
"""
struct FortranToolchain <: AbstractToolchain
    platform::CrossPlatform
    deps::Vector{JLLSource}
    gfortran_version::VersionNumber
    wrapper_prefixes::Vector{String}
    env_prefixes::Vector{String}
    lock_microarchitecture::Bool
    extra_fflags::Vector{String}
    extra_ldflags::Vector{String}
    extra_libdirs::Vector{String}
    cache_key::String

    function FortranToolchain(platform::CrossPlatform;
                              gfortran_version = nothing,
                              glibc_version = :oldest,
                              env_prefixes = [""],
                              wrapper_prefixes = ["\${triplet}-", ""],
                              lock_microarchitecture = true,
                              extra_fflags = String[],
                              extra_ldflags = String[],
                              extra_libdirs = String[])
        if isempty(wrapper_prefixes)
            throw(ArgumentError("Cannot have empty wrapper prefixes!  Did you mean [\"\"]?"))
        end
        if isempty(env_prefixes)
            throw(ArgumentError("Cannot have empty env prefixes!  Did you mean [\"\"]?"))
        end
        if sanitize(platform.target) !== nothing
            throw(ArgumentError("GFortran does not support the sanitizer of $(triplet(platform.target))"))
        end
        if os(platform.target) == "linux" && glibc_version == :oldest
            glibc_version = oldest_glibc_version(platform.target)
        end

        deps, gfortran_version = gfortran_jll_source_selection(platform, gfortran_version, glibc_version)
        check_jll_pins(deps)
        resolve_versions!(deps; julia_version=nothing)

        wrapper_prefixes = string.(wrapper_prefixes)
        env_prefixes = string.(env_prefixes)
        cache_key = string(
            "FortranToolchain-",
            bytes2hex(sha1(string(
                triplet(platform),
                gfortran_version,
                lock_microarchitecture ? "true" : "false",
                env_prefixes...,
                wrapper_prefixes...,
                "fflags", extra_fflags...,
                "ldflags", extra_ldflags...,
                "libdirs", extra_libdirs...,
            ))),
        )
        return new(
            platform,
            deps,
            gfortran_version,
            wrapper_prefixes,
            env_prefixes,
            lock_microarchitecture,
            string.(extra_fflags),
            string.(extra_ldflags),
            string.(extra_libdirs),
            cache_key,
        )
    end
end

# The GFortran major version that ships each `libgfortran` SONAME version
const LIBGFORTRAN_GFORTRAN_VERSIONS = Dict(
    3 => VersionSpec("6"),
    4 => VersionSpec("7"),
    5 => VersionSpec("8-*"),
)

"""
    libgfortran_major(gfortran_version::VersionNumber)

The `libgfortran` SONAME major version that GFortran `gfortran_version` ships.
"""
libgfortran_major(gfortran_version::VersionNumber) =
    gfortran_version.major <= 6 ? 3 : gfortran_version.major == 7 ? 4 : 5

"""
    gfortran_versionspec(target::AbstractPlatform, gfortran_version)

The `VersionSpec` that `GFortran_jll` is selected with: `gfortran_version` if given
(checked against the target's `libgfortran_version` tag), or else the spec of the GFortran
releases shipping the tagged `libgfortran` (`LIBGFORTRAN_GFORTRAN_VERSIONS`), or any
release for an untagged target.
"""
function gfortran_versionspec(target::AbstractPlatform, gfortran_version)
    tag = libgfortran_version(target)
    tag_spec = tag === nothing ? nothing : get(LIBGFORTRAN_GFORTRAN_VERSIONS, tag.major, nothing)
    if tag !== nothing && tag_spec === nothing
        throw(ArgumentError("No GFortran ships libgfortran $(tag.major) (target $(triplet(target)))"))
    end
    if gfortran_version === nothing
        return something(tag_spec, VersionSpec("*"))
    end
    spec = gfortran_version isa VersionSpec ? gfortran_version : VersionSpec(string(gfortran_version))
    if tag_spec !== nothing && isempty(intersect(spec, tag_spec))
        throw(ArgumentError("GFortran $(spec) does not ship libgfortran $(tag.major), which $(triplet(target)) is tagged with"))
    end
    return spec
end

"""
    gfortran_jll_source_selection(platform, gfortran_version, glibc_version)

The JLLs of a `FortranToolchain` and the `GFortran_jll` version they were selected for.
The libc and binutils JLLs are those of a GCC `CToolchain`, installed under `gfortran/`;
Of the rest of GCC, `gfortran` only needs `GCC_link_tools_jll`, not `GCC_jll`.
"""
function gfortran_jll_source_selection(platform::CrossPlatform, gfortran_version, glibc_version)
    # The GCC JLLs exist only for the architecture's default macOS deployment target
    # (see `macos_gcc_platform()`)
    gcc_jll_platform = Sys.isapple(platform.target) ? macos_gcc_platform(platform) : platform
    libgfortran_platform = deepcopy(gcc_jll_platform.target)

    # Pick the `GFortran_jll` release, then the rest of its GCC family at its `major.minor`,
    # which allows for patch releases of single family members (`GCC_support_libraries_jll`
    # has 14.4.1 next to 14.4.0)
    gfortran_jll = JLLSource(
        "GFortran_jll",
        gcc_jll_platform;
        uuid=Base.UUID("b3194422-466b-5d24-9364-7e770adc8712"),
        version=gfortran_versionspec(platform.target, gfortran_version),
        target="gfortran",
    )
    resolve_versions!([gfortran_jll]; julia_version=nothing)
    version = gfortran_jll.package.version
    family_spec = VersionSpec("$(version.major).$(version.minor)")
    libgfortran_platform["libgfortran_version"] = string(VersionNumber(libgfortran_major(version)))

    # The sysroot and binutils of a GCC `CToolchain`, but under `gfortran/`; its GCC family
    # is selected for its C compiler, so leave that out
    deps = JLLSource[]
    for dep in [jll_source_selection(:gcc, platform, nothing, nothing, glibc_version, false, :auto, :auto);
                binutils_jll_source_selection(:gcc, platform)]
        dep.package.name ∈ GCC_FAMILY_JLLS && continue
        push!(deps, retarget(dep, replace(dep.target, r"^gcc" => "gfortran")))
    end

    append!(deps, [
        gfortran_jll,
        # `lto1` must be of the driver's GCC version
        JLLSource(
            "GCC_link_tools_jll",
            gcc_jll_platform;
            uuid=GCC_LINK_TOOLS_JLL_UUID,
            version=family_spec,
            target="gfortran",
        ),
        JLLSource(
            "GCC_support_libraries_jll",
            gcc_jll_platform.target;
            uuid=Base.UUID("465c4c53-7f13-5720-b733-07d6cbd50c3b"),
            version=family_spec,
            exempt_from_strict_tags=true,
            target="gfortran",
        ),
        JLLSource(
            "GCC_crt_objects_jll",
            gcc_jll_platform.target;
            uuid=Base.UUID("7bc14925-bf4e-535d-80f2-90698dc22d13"),
            version=family_spec,
            exempt_from_strict_tags=true,
            target="gfortran",
        ),
        JLLSource(
            "LibGFortran_jll",
            libgfortran_platform;
            uuid=Base.UUID("9c9ced82-e2a6-5832-9acc-0c6924626766"),
            version=family_spec,
            target="gfortran",
        ),
    ])
    return deps, version
end

cache_key(toolchain::FortranToolchain) = toolchain.cache_key
# The wrapper helpers shared with `CToolchain` ask for the vendor
get_vendor(::FortranToolchain) = :gcc
platform(toolchain::FortranToolchain) = toolchain.platform

function Base.show(io::IO, toolchain::FortranToolchain)
    println(io, "FortranToolchain ($(toolchain.platform))")
    for dep in toolchain.deps
        println(io, " - $(dep.package.name[1:end-4]) v$(dep.package.version)")
    end
end

"""
    gcc_runtime_libdir(target::AbstractPlatform)

The directory, relative to a GCC installation, of its target runtime libraries
(`libgcc_s`, `libgfortran`, ...): `<triplet>/lib64` on 64-bit Linux apart from riscv64,
`<triplet>/lib` everywhere else.
"""
function gcc_runtime_libdir(target::AbstractPlatform)
    lib64 = Sys.islinux(target) && nbits(target) == 64 && arch(target) != "riscv64"
    return joinpath(gcc_target_triplet(target), lib64 ? "lib64" : "lib")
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

"""
    libgfortran_symlinks(toolchain::FortranToolchain, dir::String)

Create relative symlinks in `dir`, which is deployed at the root of the deployment prefix,
to the link-time `libgfortran` files of `gfortran/`: the static library, the development
link (`libgfortran.so`, `.dylib`, `.dll.a`) and, for ELF and Mach-O, the SONAME that the
linker resolves dependencies of shared libraries by.  They are created in the directories
that `CToolchain`'s compilers search for libraries: the GCC runtime library directory of
`gcc/`, next to `libgcc_s`, which the GCC wrappers pass with `-L`, and `clang_libdir()`.
"""
function libgfortran_symlinks(toolchain::FortranToolchain, dir::String)
    p = toolchain.platform.target
    n = libgfortran_major(toolchain.gfortran_version)
    names = if Sys.iswindows(p)
        ["libgfortran.a", "libgfortran.dll.a"]
    elseif Sys.isapple(p)
        ["libgfortran.a", "libgfortran.dylib", "libgfortran.$(n).dylib"]
    else
        ["libgfortran.a", "libgfortran.so", "libgfortran.so.$(n)"]
    end
    gfortran_libdir = joinpath("gfortran", gcc_runtime_libdir(p))
    for libdir in (joinpath("gcc", gcc_runtime_libdir(p)), clang_libdir(p))
        mkpath(joinpath(dir, libdir))
        # Up to the deployment prefix, then down into `gfortran/`
        up = joinpath(fill("..", length(splitpath(libdir)))...)
        for name in names
            symlink(joinpath(up, gfortran_libdir, name), joinpath(dir, libdir, name))
        end
    end
end

function toolchain_sources(toolchain::FortranToolchain; build_sandbox_prefix::Union{Nothing,String} = nothing)
    sources = AbstractSource[]
    push!(sources, CachedGeneratedSource(cache_key(toolchain); target="wrappers") do out_dir
        gfortran_wrappers(toolchain, out_dir)
    end)
    push!(sources, CachedGeneratedSource("$(cache_key(toolchain))-libgfortran"; target="") do out_dir
        libgfortran_symlinks(toolchain, out_dir)
    end)
    append!(sources, toolchain.deps)
    return sources
end

function toolchain_env(toolchain::FortranToolchain, deployed_prefix::String;
                       build_sandbox_prefix::Union{Nothing,String} = nothing)
    env = Dict{String,String}()
    insert_PATH!(env, :PRE, [
        joinpath(deployed_prefix, "wrappers"),
    ])

    # Like `CToolchain`, point at the most specific (longest) wrapper prefix
    gcc_triplet = triplet(gcc_platform(toolchain.platform.target))
    wrapper_prefixes = replace.(toolchain.wrapper_prefixes, ("\${triplet}" => gcc_triplet,))
    wrapper_prefix = wrapper_prefixes[argmax(length.(wrapper_prefixes))]
    for env_prefix in toolchain.env_prefixes
        env["$(env_prefix)FC"] = "$(wrapper_prefix)gfortran"
        env["$(env_prefix)F77"] = "$(wrapper_prefix)gfortran"
        env["$(env_prefix)F90"] = "$(wrapper_prefix)gfortran"
    end
    return env
end

"""
    gfortran_wrappers(toolchain::FortranToolchain, dir::String)

Generate the `gfortran`, `f77` and `f95` wrappers into `dir`, with the flags that
`CToolchain`'s GCC wrappers pass (microarchitecture, macOS deployment target, library
directories, reproducibility flags) where they apply to Fortran.  Unlike the C wrappers,
they don't use `ccache`, which can't follow Fortran module dependencies.
"""
function gfortran_wrappers(toolchain::FortranToolchain, dir::String)
    p = toolchain.platform.target
    toolchain_prefix = "\$(dirname \"\${WRAPPER_DIR}\")/gfortran"
    gcc_version = toolchain.gfortran_version

    function _gfortran_wrapper(io)
        add_microarchitectural_flags(io, toolchain)
        add_unwind_table_flags(io, toolchain, gcc_version)
        compile_flagmatch(io) do io
            append_flags(io, :PRE, toolchain.extra_fflags)
        end
        link_flagmatch(io) do io
            append_flags(io, :POST, toolchain.extra_ldflags)
            append_flags(io, :POST, ["-L$(dir)" for dir in toolchain.extra_libdirs])
        end
        add_macos_flags(io, toolchain)

        if Sys.islinux(p) || Sys.isfreebsd(p)
            # Our own runtime libraries take precedence over any in the user's library
            # directories (e.g. `CompilerSupportLibraries_jll`'s in `${libdir}`)
            libdir = "$(toolchain_prefix)/$(gcc_runtime_libdir(p))"
            append_flags(io, :POST, ["-L$(libdir)", "-Wl,-rpath-link,$(libdir)"])
        end

        if Sys.isapple(p)
            # See `gcc_wrappers()`
            append_flags(io, :PRE, "--sysroot=$(toolchain_prefix)/$(toolchain_jll_triplet(p))")
        end

        flagmatch(io, [!flag"-frandom-seed"r]) do io
            append_flags(io, :PRE, "-frandom-seed=0x\${ARGS_HASH}")
        end

        link_flagmatch(io) do io
            # See `gcc_wrappers()`
            if arch(p) == "powerpc64le" && Sys.islinux(p) && gcc_version.major in (4, 5, 7)
                append_flags(io, :POST, [
                    "-L$(toolchain_prefix)/$(gcc_target_triplet(p))/sys-root/lib64",
                    "-Wl,-rpath-link,$(toolchain_prefix)/$(gcc_target_triplet(p))/sys-root/lib64",
                ])
            end
            if Sys.iswindows(p)
                append_flags(io, :POST, "-Wl,--no-insert-timestamp")
            end
        end

        if (Sys.islinux(p) || Sys.isfreebsd(p)) && !isempty(toolchain.extra_libdirs)
            link_flagmatch(io) do io
                append_flags(io, :POST, ["-Wl,-rpath-link,$(dir)" for dir in toolchain.extra_libdirs])
            end
        end
    end

    gfortran = "$(gcc_jll_triplet(p))-gfortran"
    for tool in ("gfortran", "f77", "f95")
        make_tool_wrappers(toolchain, dir, tool, gfortran; wrapper=_gfortran_wrapper, toolchain_prefix)
    end
end

supported_platforms(::Type{FortranToolchain}; experimental::Bool = false) =
    filter(p -> sanitize(p) === nothing, supported_platforms(CToolchain; experimental))
