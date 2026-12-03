using BinaryBuilderAuditor: oldest_admitted_libstdcxx
using BinaryBuilderToolchains: gcc_libstdcxx_version, available_gcc_majors, gcc_versionspec
using Pkg.Types: VersionSpec

"""
    default_gcc_version(julia_compat::AbstractString;
                        available::Vector{<:Integer} = available_gcc_majors())

The `gcc_version` that `build_tarballs()` gives its `CToolchain`s when the recipe sets
none: a list of GCC major versions, in order of preference, for `CToolchain` to pick the
first of that has a build for the target (see `BinaryBuilderToolchains.select_gcc_family()`).

A GCC major version is compatible with `julia_compat` when its newest release (the one a
major version resolves to) ships a libstdc++ no newer than the one bundled with every
Julia release that `julia_compat` admits, so that binaries built with it can't need
`GLIBCXX_*` symbols that Julia's libstdc++ lacks.  The compatible major versions come
first, newest first, then the others, oldest first.  When there are no compatible ones,
this warns (once per session); the package audit still rejects binaries that actually
use too-new symbols.
"""
function default_gcc_version(julia_compat::AbstractString;
                             available::Vector{<:Integer} = available_gcc_majors())
    majors = sort(unique(available))
    oldest = oldest_admitted_libstdcxx(julia_compat)
    function is_compatible(major)
        oldest === nothing && return true
        libstdcxx = gcc_libstdcxx_version(major)
        return libstdcxx !== nothing && libstdcxx <= last(oldest).libstdcxx
    end
    compatible = filter(is_compatible, majors)
    others = filter(!is_compatible, majors)

    if isempty(compatible)
        julia_version, entry = oldest
        @warn("No available GCC ships a libstdc++ as old as the one bundled with Julia $(julia_version); building with GCC $(first(others)), the oldest available",
              julia_compat, julia_libstdcxx=entry.libstdcxx, available=join(majors, ", "),
              _id=Symbol("default_gcc_version_", julia_compat), maxlog=1)
    end
    return [VersionSpec(string(m)) for m in vcat(reverse(compatible), others)]
end

"""
    apply_gcc_version(toolchains::Vector, gcc_version)

Copies of `toolchains` in which each platformless `CToolchain()` that doesn't set its own
`gcc_version` gets `gcc_version`.
"""
function apply_gcc_version(toolchains::Vector, gcc_version)
    return map(toolchains) do tc
        if isa(tc, PlatformlessWrapper{CToolchain}) && !haskey(tc.kwargs, :gcc_version)
            tc = copy(tc)
            tc.kwargs[:gcc_version] = gcc_version
        end
        return tc
    end
end

# Whether `apply_gcc_version()` would set `gcc_version` on any of `toolchains`
needs_gcc_version(toolchains::Vector) =
    any(tc -> isa(tc, PlatformlessWrapper{CToolchain}) && !haskey(tc.kwargs, :gcc_version), toolchains)
