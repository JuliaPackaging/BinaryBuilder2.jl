using JLLGenerator, Pkg
export AuditInfo, AuditDependencyInfo

struct AuditDependencyInfo
    # Library products of the JLL, for the platform being audited
    libs::Vector{AbstractJLLProduct}
    # Where its artifact is unpacked, if it is
    artifact_dir::Union{Nothing,String}
end
AuditDependencyInfo(libs::Vector{<:AbstractJLLProduct}; artifact_dir::Union{Nothing,String} = nothing) =
    AuditDependencyInfo(libs, artifact_dir)

"""
    AuditDependencyInfo(jll::JLLInfo, platform)

Describes `jll`'s build for `platform`, finding `artifact_dir` in the depots.
"""
function AuditDependencyInfo(jll::JLLInfo, platform::AbstractPlatform)
    build = select_platform(jll, platform)
    libs = AbstractJLLProduct[p for p in build.products if isa(p, JLLLibraryProduct) || isa(p, JLLStaticLibraryProduct)]
    artifact_dir = nothing
    if isa(build.artifact, JLLArtifactBinding)
        path = Pkg.Artifacts.artifact_path(Base.SHA1(build.artifact.treehash))
        if isdir(path)
            artifact_dir = path
        end
    end
    return AuditDependencyInfo(libs; artifact_dir)
end

struct AuditLibraryInfo
    # The JLL's package name, e.g. `:Zlib_jll`
    jll_name::Symbol
    # Product varname providing this library
    varname::Symbol
    # Relative to that JLL's prefix, path to library
    path::String
end

struct AuditInfo
    # Each dependency, keyed by package name (`:Zlib_jll`)
    deps::Dict{Symbol,AuditDependencyInfo}
    sonames::Dict{String,AuditLibraryInfo}
end

function AuditInfo(deps::Dict{Symbol,AuditDependencyInfo})
    sonames = Dict{String,AuditLibraryInfo}()
    for (jll_name, dep) in deps, lib in dep.libs
        isa(lib, JLLStaticLibraryProduct) && continue # static archives have no SONAME
        sonames[basename(lib.soname)] = AuditLibraryInfo(jll_name, lib.varname, lib.path)
    end
    return AuditInfo(deps, sonames)
end
AuditInfo() = AuditInfo(Dict{Symbol,AuditDependencyInfo}())
