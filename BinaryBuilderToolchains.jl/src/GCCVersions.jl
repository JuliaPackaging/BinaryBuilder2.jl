using Pkg.Types: VersionSpec

export gcc_libstdcxx_version, available_gcc_majors

const GCC_JLL_UUID = Base.UUID("ec15993a-68c6-5861-8652-ef539d7ffb0b")
const GCC_LINK_TOOLS_JLL_UUID = Base.UUID("945d6cbe-18fe-53fc-b812-7fca3079953b")

# The GCC major versions that General has `GCC_jll` builds of (along with matching
# `GCC_link_tools_jll`, `LibStdCxx_jll`, `GCC_support_libraries_jll` and
# `GCC_crt_objects_jll` builds, from Yggdrasil's `G/GCC/GCC@<version>`), each with a
# predicate on the target platforms it has builds for.  Add a major version here once its JLLs are registered; a major version
# resolves to its newest registered release.
const GCC_MAJOR_VERSIONS = [
    # No aarch64-darwin or RISC-V port; no MemorySanitizer libstdc++
    6  => p -> !(Sys.isapple(p) && arch(p) == "aarch64") && arch(p) != "riscv64" && !uses_msan(p),
    # No aarch64-darwin port; no MemorySanitizer libstdc++
    7  => p -> !(Sys.isapple(p) && arch(p) == "aarch64") && !uses_msan(p),
    9  => p -> !(Sys.isapple(p) && arch(p) == "aarch64") && !uses_msan(p),
    # No MemorySanitizer libstdc++
    11 => p -> !uses_msan(p),
    12 => p -> !uses_msan(p),
    13 => p -> !uses_msan(p),
    14 => p -> true,
    15 => p -> true,
]

"""
    check_gcc_binutils(gcc_version::VersionNumber, binutils_version::VersionNumber, target::AbstractPlatform)

Throws an `ArgumentError` if `Binutils_jll` `binutils_version` can't assemble what GCC
`gcc_version` generates for `target`: for riscv64, GCC 15 passes the assembler extensions
(e.g. `zca`, implied by `c`) that binutils 2.41 doesn't know.
"""
function check_gcc_binutils(gcc_version::VersionNumber, binutils_version::VersionNumber, target::AbstractPlatform)
    if gcc_version.major >= 15 && arch(target) == "riscv64" && binutils_version < v"2.47"
        throw(ArgumentError("GCC $(gcc_version.major) for $(triplet(target)) needs `binutils_version` v2.47.1 or later, not v$(binutils_version)"))
    end
    return nothing
end

"""
    available_gcc_majors(target::Union{Nothing,AbstractPlatform} = nothing)

The GCC major versions in `GCC_MAJOR_VERSIONS` that have builds for `target` (all of them
if `target` is `nothing`), oldest first.
"""
available_gcc_majors(target::Union{Nothing,AbstractPlatform} = nothing) =
    sort([major for (major, supports) in GCC_MAJOR_VERSIONS if target === nothing || supports(target)])

# The libstdc++ shared-library version (`libstdc++.so.6.0.N`, which defines
# `GLIBCXX_3.4.N`) that the newest release of each GCC series ships, from
# https://gcc.gnu.org/onlinedocs/libstdc++/manual/abi.html.  Some series change it in a
# minor release (7.2, 9.2, 9.3, 13.2), so earlier releases of those ship an older one.
const GCC_LIBSTDCXX_VERSIONS = Dict(
    5  => v"6.0.21",
    6  => v"6.0.22",
    7  => v"6.0.24",
    8  => v"6.0.25",
    9  => v"6.0.28",
    10 => v"6.0.28",
    11 => v"6.0.29",
    12 => v"6.0.30",
    13 => v"6.0.32",
    14 => v"6.0.33",
    15 => v"6.0.34",
)

"""
    gcc_libstdcxx_version(major::Integer)

The libstdc++ shared-library version (e.g. `v"6.0.33"` for `libstdc++.so.6.0.33`) that the
newest release of GCC `major` ships, or `nothing` for a series that `GCC_LIBSTDCXX_VERSIONS`
doesn't record.
"""
gcc_libstdcxx_version(major::Integer) = get(GCC_LIBSTDCXX_VERSIONS, major, nothing)

"""
    gcc_versionspec(gcc_version)

Normalize a user-supplied GCC version to a `VersionSpec`: a `VersionSpec` is taken as
is, a string (e.g. `"14"`) or integer as a `VersionSpec` of it, and a `VersionNumber`
must be a bare major version (`v"14"`, as BinaryBuilder's `preferred_gcc_version` used),
since it can't express a range of minor versions.
"""
gcc_versionspec(gcc_version::VersionSpec) = gcc_version
gcc_versionspec(gcc_version::AbstractString) = VersionSpec(gcc_version)
gcc_versionspec(gcc_version::Integer) = VersionSpec(string(gcc_version))
function gcc_versionspec(gcc_version::VersionNumber)
    if gcc_version != VersionNumber(gcc_version.major)
        throw(ArgumentError("GCC version $(gcc_version) is not a bare major version; pass a `VersionSpec` such as `VersionSpec(\"$(gcc_version.major).$(gcc_version.minor)\")` to select a minor version"))
    end
    return VersionSpec(string(gcc_version.major))
end
gcc_versionspec(gcc_version) = throw(ArgumentError("Invalid `gcc_version` $(repr(gcc_version)); expected a `VersionSpec`, string, integer or `VersionNumber`"))

"""
    gcc_version_candidates(gcc_version)

The `VersionSpec`s to try, in order, for `CToolchain`'s `gcc_version`: `nothing` tries
each available major version, newest first; a vector is a list of preferences; anything
else is a single version (see `gcc_versionspec()`).
"""
function gcc_version_candidates(gcc_version)
    if gcc_version === nothing
        return [VersionSpec(string(m)) for m in reverse(available_gcc_majors())]
    elseif isa(gcc_version, AbstractVector)
        isempty(gcc_version) && throw(ArgumentError("`gcc_version` cannot be an empty list"))
        return gcc_versionspec.(gcc_version)
    else
        return [gcc_versionspec(gcc_version)]
    end
end

# The JLLs that make up one GCC build, and must be installed at matching versions
const GCC_FAMILY_JLLS = ("GCC_jll", "GCC_link_tools_jll", "LibStdCxx_jll", "GCC_support_libraries_jll", "GCC_crt_objects_jll")
