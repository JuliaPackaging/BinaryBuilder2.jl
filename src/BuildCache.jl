using MultiHashParsing, TOML, StructEquality
using BinaryBuilderSources: atomic_write
using JLLGenerator: component_name
import FileWatching
export BuildCache

"""
    BuildCacheBuildEntry

The `BuildCache` records a few pieces of information that exist per-build,
such as the build environment, the build log, the sources' `JLLSourceRecord`s
(so that packaging a cached build doesn't need the sources on disk) and the
versions its JLL dependencies resolved to (so that packaging doesn't need to
resolve them again to write their compat bounds).  This structure is what holds
those values.  `source_records` and `dependency_versions` are `nothing` for entries
stored without them.  See `BuildCacheExtractEntry` for the pieces that are per-
extraction instead.
"""
@struct_hash_equal struct BuildCacheBuildEntry
    log_artifact::SHA1Hash
    env::Dict{String,String}
    source_records::Union{Nothing,Vector{JLLSourceRecord}}
    dependency_versions::Union{Nothing,Dict{String,VersionNumber}}
end
BuildCacheBuildEntry(log_artifact::SHA1Hash, env::Dict{String,String},
                     source_records::Union{Nothing,Vector{JLLSourceRecord}} = nothing) =
    BuildCacheBuildEntry(log_artifact, env, source_records, nothing)

"""
    export_source_records(records::Vector{JLLSourceRecord}, path::String)

Write `records` out as a TOML file, read back by `import_source_records()`.
"""
function export_source_records(records::Vector{JLLSourceRecord}, path::String)
    open(path; write=true) do io
        TOML.print(io, Dict("sources" => generate_toml_dict.(records)))
    end
end

"""
    import_source_records(path::String)

Read the `JLLSourceRecord`s written by `export_source_records()`, or return
`nothing` if `path` does not exist.
"""
function import_source_records(path::String)
    if !isfile(path)
        return nothing
    end
    return JLLSourceRecord[parse_toml_dict(JLLSourceRecord, d) for d in TOML.parsefile(path)["sources"]]
end

"""
    export_dependency_versions(versions::Dict{String,VersionNumber}, path::String)

Write the resolved versions of a build's JLL dependencies (keyed by package name) out
as a TOML file, read back by `import_dependency_versions()`.
"""
function export_dependency_versions(versions::Dict{String,VersionNumber}, path::String)
    open(path; write=true) do io
        TOML.print(io, Dict("dependency_versions" => Dict(name => string(v) for (name, v) in versions)))
    end
end

"""
    import_dependency_versions(path::String)

Read the versions written by `export_dependency_versions()`, or return `nothing` if
`path` does not exist.
"""
function import_dependency_versions(path::String)
    if !isfile(path)
        return nothing
    end
    return Dict{String,VersionNumber}(
        name => VersionNumber(v) for (name, v) in TOML.parsefile(path)["dependency_versions"]
    )
end


"""
    BuildCacheExtractEntry

The `BuildCache` primarily stores pieces of information related to a particular
extraction, such as the extraction artifact ID, the extraction log, the library
dependency structure, etc...  All the pieces needed to actually perform JLL
packaging without needing to run a build again.

This struct contains those pieces, see `BuildCacheBuildEntry` for the pieces
that are per build, not per extraction.
"""
@struct_hash_equal struct BuildCacheExtractEntry
    artifact::SHA1Hash
    log_artifact::SHA1Hash
    jll_lib_products::Vector{AbstractJLLProduct}
    runtime_requirements::RuntimeRequirements
    components::Dict{String,SHA1Hash}
end
BuildCacheExtractEntry(artifact, log_artifact, jll_lib_products, runtime_requirements) =
    BuildCacheExtractEntry(artifact, log_artifact, jll_lib_products, runtime_requirements, Dict{String,SHA1Hash}())

"""
    BuildCache

This cache stores all necessary information to skip previously successful builds.
If a previous build and extraction generated an artifact, stored its logs, analyzed
the library dependency structure, etc... all of that is stored within the
`BuildCache` so that future builds of _the exact same source_ can be skipped.
The cache keys are purposefully quite sensitive (if anything in the sources, or even
just the sources of BinaryBuilder2 changes, the build will be re-run).

The `BuildCache` is serialized to disk and loaded on future BinaryBuilder2 sessions.
Future work includes creating a networked backend to allow sharing of build cache
objects across machines (or even the internet).

To disable the BuildCache, see the `--disable-caches` argument to `build_tarballs.jl`,
or the `disabled_caches` keyword argument to `BuildMeta`.
"""
struct BuildCache
    # Where our cache database are serialized out to
    cache_dir::String

    # This is where our artifacts are stored.  For simplicity, we lock ourselves to a
    # single artifact directory rather than doing the typical depot-based lookup.
    artifacts_dir::String

    # This maps from spec_hash(::BuildConfig) -> BuildCacheBuildEntry
    build_entries::Dict{SHA1Hash,BuildCacheBuildEntry}

    # This maps from spec_hash(::ExtractConfig) -> BuildCacheExtractEntry
    extract_entries::Dict{SHA1Hash,BuildCacheExtractEntry}

    function BuildCache(cache_dir::String, artifacts_dir::String,
                        build_entries::Dict{SHA1Hash,BuildCacheBuildEntry},
                        extract_entries::Dict{SHA1Hash,BuildCacheExtractEntry})
        mkpath(cache_dir)
        mkpath(artifacts_dir)
        bc = new(cache_dir, artifacts_dir, build_entries, extract_entries)
        push!(get_exit_hooks(), bc)
        return bc
    end
end

function Base.show(io::IO, bc::BuildCache)
    println(io, "BuildCache")
    println(io, "  - database in $(bc.cache_dir)")
    println(io, "  - artifacts in $(bc.artifacts_dir)")
    println(io, "  - $(length(bc.build_entries)) builds")
    println(io, "  - $(length(bc.extract_entries)) extractions")
end

default_buildcache_dir() = @get_scratch!("buildcache_database")

function BuildCache(;cache_dir = default_buildcache_dir(), artifacts_dir = joinpath(first(Base.DEPOT_PATH), "artifacts"))
    return BuildCache(
        cache_dir,
        artifacts_dir,
        Dict{SHA1Hash,BuildCacheBuildEntry}(),
        Dict{SHA1Hash,BuildCacheExtractEntry}(),
    )
end

function Base.put!(bc::BuildCache,
                   build_hash::SHA1Hash, extract_hash::SHA1Hash,
                   b::BuildCacheBuildEntry, e::BuildCacheExtractEntry)
    bc.build_entries[build_hash] = b
    bc.extract_entries[extract_hash] = e
end

function Base.put!(bc::BuildCache,
                   build_hash::SHA1Hash, extract_hash::SHA1Hash,
                   build_log_artifact_hash::SHA1Hash, env::Dict{String,String},
                   artifact_hash::SHA1Hash, extract_log_artifact_hash::SHA1Hash, jll_lib_products::Vector{<:AbstractJLLProduct},
                   runtime_requirements::RuntimeRequirements;
                   source_records::Union{Nothing,Vector{JLLSourceRecord}} = nothing,
                   dependency_versions::Union{Nothing,Dict{String,VersionNumber}} = nothing,
                   components::Dict{String,SHA1Hash} = Dict{String,SHA1Hash}())
    put!(
        bc,
        build_hash, extract_hash,
        BuildCacheBuildEntry(
            build_log_artifact_hash,
            env,
            source_records,
            dependency_versions,
        ),
        BuildCacheExtractEntry(
            artifact_hash,
            extract_log_artifact_hash,
            jll_lib_products,
            runtime_requirements,
            components,
        ),
    )
end
function Base.put!(bc::BuildCache, extract_result::ExtractResult)
    build_result = extract_result.config.build
    return put!(
        bc,
        spec_hash(build_result.config),
        spec_hash(extract_result.config),
        build_result.log_artifact,
        build_result.env,
        SHA1Hash(extract_result.artifact),
        extract_result.log_artifact,
        extract_result.jll_lib_products,
        extract_result.runtime_requirements;
        build_result.source_records,
        build_result.dependency_versions,
        extract_result.components,
    )
end

function Base.haskey(bc::BuildCache, build_hash::SHA1Hash, extract_hash::SHA1Hash)
    # Fail out if we don't have mappings for these hashes at all
    if !haskey(bc.build_entries, build_hash) || !haskey(bc.extract_entries, extract_hash)
        return false
    end

    build_entry = bc.build_entries[build_hash]
    extract_entry = bc.extract_entries[extract_hash]

    # Only return true if all of the artifacts recorded here still exist on-disk
    _isdir(hash) = isdir(joinpath(bc.artifacts_dir, bytes2hex(hash)))
    return all(_isdir.([build_entry.log_artifact, extract_entry.artifact, extract_entry.log_artifact, values(extract_entry.components)...]))
end

function Base.get(bc::BuildCache, build_hash::SHA1Hash, extract_hash::SHA1Hash)
    return (
        get(bc.build_entries, build_hash, nothing),
        get(bc.extract_entries, extract_hash, nothing),
    )
end

function Base.get(bc::BuildCache, extract_config::ExtractConfig)
    build_hash = spec_hash(extract_config.build.config)
    extract_hash = spec_hash(extract_config)
    return get(bc, build_hash, extract_hash)
end

function export_archive(bc::BuildCache, build_hash::SHA1Hash, extract_hash::SHA1Hash, output_path::String)
    function if_missing(f::Function, name::String)
        path = joinpath(output_path, name)
        if !isfile(path)
            f(path)
        end
    end
    function if_missing_artifact(name::String, artifact::SHA1Hash)
        if_missing(name) do path
            export_artifact!(joinpath(bc.artifacts_dir, bytes2hex(artifact)), path; compressor="zstd")
        end
    end

    # Export BuildCacheBuildEntry
    build_entry = bc.build_entries[build_hash]
    bh = string(build_hash)
    if_missing_artifact("$(bh)-log_artifact.tar.zst", build_entry.log_artifact)
    if_missing("$(bh).env") do path
        open(path; write=true) do io
            write(io, serialize_env_block(build_entry.env))
        end
    end
    if build_entry.source_records !== nothing
        if_missing("$(bh).sources.toml") do path
            export_source_records(build_entry.source_records, path)
        end
    end
    if build_entry.dependency_versions !== nothing
        if_missing("$(bh).deps.toml") do path
            export_dependency_versions(build_entry.dependency_versions, path)
        end
    end

    # Export BuildCacheExtractEntry
    extract_entry = bc.extract_entries[extract_hash]
    eh = string(extract_hash)
    if_missing_artifact("$(bh)-$(eh)-artifact.tar.zst", extract_entry.artifact)
    if_missing_artifact("$(bh)-$(eh)-log_artifact.tar.zst", extract_entry.log_artifact)
    for (component, hash) in extract_entry.components
        if_missing_artifact("$(bh)-$(eh)-component-$(component).tar.zst", hash)
    end
    if_missing("$(bh)-$(eh).jlp") do path
        export_jll_lib_products(extract_entry.jll_lib_products, extract_entry.runtime_requirements, path)
    end
end

function import_archives(bc::BuildCache, dir::String)
    # Use `.jlp` files in the `dir` to find all (build_hash, extract_hash) pairings
    jlp_files = filter(endswith(".jlp"), readdir(dir))
    jlp_files = [f[1:end-4] for f in jlp_files]
    build_extract_pairs = split.(jlp_files, ("-",))
    for (bh, eh) in build_extract_pairs
        function import_artifact(name::String)
            path = joinpath(dir, name)
            if !isfile(path)
                error("Missing artifact '$(path)'")
            end
            return Pkg.Artifacts.with_artifacts_directory(bc.artifacts_dir) do
                Pkg.Artifacts.create_artifact() do artifact_dir
                    unarchive(path, artifact_dir; compressor="zstd")
                end
            end
        end

        # Construct BuildCacheBuildEntry
        local build_entry
        try
            build_log_artifact = import_artifact("$(bh)-log_artifact.tar.zst")
            build_env = parse_env_block(String(read(joinpath(dir, "$(bh).env"))))
            source_records = import_source_records(joinpath(dir, "$(bh).sources.toml"))
            dependency_versions = import_dependency_versions(joinpath(dir, "$(bh).deps.toml"))
            build_entry = BuildCacheBuildEntry(build_log_artifact, build_env, source_records, dependency_versions)
        catch ex
            @warn("Unable to import build, it will have to run again", exception=ex, build_hash=bh)
            continue
        end

        # Construct BuildCacheExtractEntry
        local extract_entry
        try
            extract_artifact = import_artifact("$(bh)-$(eh)-artifact.tar.zst")
            extract_log_artifact = import_artifact("$(bh)-$(eh)-log_artifact.tar.zst")
            jll_lib_products, runtime_requirements = import_jll_lib_products(joinpath(dir, "$(bh)-$(eh).jlp"))
            components = Dict{String,SHA1Hash}(
                component => import_artifact("$(bh)-$(eh)-component-$(component).tar.zst")
                for component in unique(component_name.(jll_lib_products)) if component !== nothing
            )
            extract_entry = BuildCacheExtractEntry(
                extract_artifact,
                extract_log_artifact,
                jll_lib_products,
                runtime_requirements,
                components,
            )
        catch ex
            @warn("Unable to import extraction, it will have to run again", exception=ex, build_hash=bh, extract_hash=eh)
            continue
        end

        # Insert it into bc
        put!(bc, SHA1Hash(bh), SHA1Hash(eh), build_entry, extract_entry)
        @debug("Successfully imported BuildCacheEntries", build_hash=bh, build_entry, extract_hash=eh, extract_entry)
    end
end


is_sha1_hex(str::AbstractString) = occursin(r"^[0-9a-f]{40}$", str)

# Write `path` through a staging file that is then renamed into place, so that a reader
# (or a crash) never sees a partially written or interleaved file.
write_db_file(f::Function, path::String) = atomic_write(staging_path -> open(f, staging_path; write=true), path)

function load_build_entries!(build_entries::Dict{SHA1Hash,BuildCacheBuildEntry}, cache_dir::String)
    safe_open(joinpath(cache_dir, "build_entries.db"); read=true) do io
        for line in readlines(io)
            parts = split(line, " ")
            length(parts) == 2 || continue
            build_hash_str, log_artifact_hash_str = parts
            if !is_sha1_hex(build_hash_str) || !is_sha1_hex(log_artifact_hash_str)
                @warn("Skipping malformed line in build cache database", path=joinpath(cache_dir, "build_entries.db"), line=first(line, 200))
                continue
            end
            env_path = joinpath(cache_dir, "envs", "$(build_hash_str).env")
            if !isfile(env_path)
                continue
            end
            try
                build_hash = SHA1Hash(build_hash_str)
                log_artifact_hash = SHA1Hash(log_artifact_hash_str)
                env = parse_env_block(String(read(env_path)))
                source_records = import_source_records(joinpath(cache_dir, "sources", "$(build_hash_str).toml"))
                dependency_versions = import_dependency_versions(joinpath(cache_dir, "dependency_versions", "$(build_hash_str).toml"))
                build_entries[build_hash] = BuildCacheBuildEntry(log_artifact_hash, env, source_records, dependency_versions)
            catch
                @debug("skip: build entry malformed", build_hash=build_hash_str)
                continue
            end
        end
    end
end

function load_extract_entries!(extract_entries::Dict{SHA1Hash,BuildCacheExtractEntry}, cache_dir::String)
    safe_open(joinpath(cache_dir, "extract_entries.db"); read=true) do io
        for line in readlines(io)
            parts = split(line, " ")
            length(parts) >= 3 || continue
            extract_hash_str, artifact_hash_str, log_artifact_hash_str = parts[1:3]
            # Any further columns are components, as `name=hash`
            component_strs = split.(parts[4:end], "="; limit=2)
            if !all(is_sha1_hex, parts[1:3]) || !all(c -> length(c) == 2 && is_sha1_hex(c[2]), component_strs)
                @warn("Skipping malformed line in build cache database", path=joinpath(cache_dir, "extract_entries.db"), line=first(line, 200))
                continue
            end
            jlp_path = joinpath(cache_dir, "jll_lib_products", "$(extract_hash_str).jlp")
            if !isfile(jlp_path)
                @debug("skip: jlp nonexistent", extract_hash=extract_hash_str)
                continue
            end
            local jll_lib_products, runtime_requirements
            try
                jll_lib_products, runtime_requirements = import_jll_lib_products(jlp_path)
            catch
                @debug("skip: jlp malformed", extract_hash=extract_hash_str)
                continue
            end
            try
                extract_hash = SHA1Hash(extract_hash_str)
                artifact_hash = SHA1Hash(artifact_hash_str)
                log_artifact_hash = SHA1Hash(log_artifact_hash_str)
                components = Dict{String,SHA1Hash}(name => SHA1Hash(hash) for (name, hash) in component_strs)
                extract_entries[extract_hash] = BuildCacheExtractEntry(
                    artifact_hash,
                    log_artifact_hash,
                    jll_lib_products,
                    runtime_requirements,
                    components,
                )
            catch
                @debug("skip: extract entry malformed", extract_hash=extract_hash_str)
                continue
            end
        end
    end
end

function save_cache(bc::BuildCache)
    # Only try to save if the cache_dir still exists.  For temporary universes, this will not be the case.
    if !isdir(bc.cache_dir)
        return
    end

    # Processes that share `cache_dir` (e.g. concurrent builds) each merge the on-disk
    # entries into their own; holding this lock from loading to writing keeps one
    # process from overwriting entries that another saved in the meantime.  A lock
    # left behind by a process that died is taken over once it goes stale.
    FileWatching.Pidfile.mkpidlock(joinpath(bc.cache_dir, "save_cache.lock"); stale_age=60) do
        save_cache_locked(bc)
    end
end

function save_cache_locked(bc::BuildCache)
    # Write out `artifacts_dir` so that we can persist that setting properly
    write_db_file(joinpath(bc.cache_dir, "artifacts_dir")) do io
        println(io, bc.artifacts_dir)
    end

    # Reload the on-disk state and merge with our in-memory entries before writing.
    # This prevents data loss when multiple BuildCache objects share the same cache_dir
    # (e.g. multiple BuildMeta objects in one process) and save sequentially at exit.
    merged_build_entries = Dict{SHA1Hash,BuildCacheBuildEntry}()
    load_build_entries!(merged_build_entries, bc.cache_dir)
    merge!(merged_build_entries, bc.build_entries)

    merged_extract_entries = Dict{SHA1Hash,BuildCacheExtractEntry}()
    load_extract_entries!(merged_extract_entries, bc.cache_dir)
    merge!(merged_extract_entries, bc.extract_entries)

    # Serialize out build entries
    mkpath(joinpath(bc.cache_dir, "envs"))
    mkpath(joinpath(bc.cache_dir, "sources"))
    mkpath(joinpath(bc.cache_dir, "dependency_versions"))
    write_db_file(joinpath(bc.cache_dir, "build_entries.db")) do io
        for (build_hash, b) in merged_build_entries
            println(io, "$(bytes2hex(build_hash)) $(bytes2hex(b.log_artifact))")

            # Environment mappings get saved to a separate file, to ease serialization
            env_string = serialize_env_block(b.env)
            env_path = joinpath(bc.cache_dir, "envs", "$(bytes2hex(build_hash)).env")
            if filesize(env_path) != length(env_string)
                open(env_path; write=true) do io
                    write(io, env_string)
                end
            end

            if b.source_records !== nothing
                export_source_records(b.source_records, joinpath(bc.cache_dir, "sources", "$(bytes2hex(build_hash)).toml"))
            end
            if b.dependency_versions !== nothing
                export_dependency_versions(b.dependency_versions, joinpath(bc.cache_dir, "dependency_versions", "$(bytes2hex(build_hash)).toml"))
            end
        end
    end

    # Serialize out extraction output cache
    mkpath(joinpath(bc.cache_dir, "jll_lib_products"))
    write_db_file(joinpath(bc.cache_dir, "extract_entries.db")) do io
        for (extract_hash, e) in merged_extract_entries
            component_columns = join(" $(name)=$(bytes2hex(hash))" for (name, hash) in sort(collect(e.components); by=first))
            println(io, "$(bytes2hex(extract_hash)) $(bytes2hex(e.artifact)) $(bytes2hex(e.log_artifact))$(component_columns)")

            # JLL library information gets saved to a separate file, to ease serialization
            jlp_path = joinpath(bc.cache_dir, "jll_lib_products", "$(bytes2hex(extract_hash)).jlp")
            export_jll_lib_products(e.jll_lib_products, e.runtime_requirements, jlp_path)
        end
    end
end


function safe_readdir(path::AbstractString; kwargs...)
    try
        return readdir(path; kwargs...)
    catch
        return String[]
    end
end

function safe_open(func, file; kwargs...)
    if isfile(file)
        open(func, file; kwargs...)
    end
end

function load_cache(cache_dir::String = default_buildcache_dir())
    artifacts_dir = Ref(joinpath(first(Base.DEPOT_PATH), "artifacts"))

    build_entries = Dict{SHA1Hash,BuildCacheBuildEntry}()
    load_build_entries!(build_entries, cache_dir)

    extract_entries = Dict{SHA1Hash,BuildCacheExtractEntry}()
    load_extract_entries!(extract_entries, cache_dir)

    safe_open(joinpath(cache_dir, "artifacts_dir"); read=true) do io
        new_artifacts_dir = first(readlines(io))

        # We had a bug for a while that wrote out an empty string here, which is totally busted.
        # Let's reject that to get things working without having to fix all the installs manually.
        if !isempty(new_artifacts_dir)
            artifacts_dir[] = new_artifacts_dir
        end
    end

    return BuildCache(cache_dir, artifacts_dir[], build_entries, extract_entries)
end

function prune!(bc::BuildCache)
    _isdir(hash) = isdir(joinpath(bc.artifacts_dir, bytes2hex(hash)))
    
    # See which artifacts are still existant
    filter!(bc.build_entries) do (build_hash, b)
        return _isdir(b.log_artifact)
    end
    filter!(bc.extract_entries) do (extract_hash, e)
        return _isdir(e.artifact) && _isdir(e.log_artifact) && all(_isdir, values(e.components))
    end

    function should_delete(hashes, ext, filename)
        # Delete anything that doesn't have the right extension
        if !endswith(filename, ext)
            return true
        end

        # Delete anything that isn't a hash name:
        hash = try
            SHA1Hash(filename[1:end-length(ext)])
        catch
            return true
        end

        # Delete anything that has a hash that doesn't appear in `hashes`:
        if hash ∉ hashes
            return true
        end

        # Keep everything else
        return false
    end

    function prune_aux_dir(hashes, ext, subdir)
        for filename in safe_readdir(subdir)
            if should_delete(hashes, ext, filename)
                rm(joinpath(subdir, filename); force=true)
            end
        end
    end

    # Next, prune the environments and jll_lib_products to match the hashes that are preserved
    prune_aux_dir(keys(bc.build_entries), ".env", joinpath(bc.cache_dir, "envs"))
    prune_aux_dir(keys(bc.extract_entries), ".jlp", joinpath(bc.cache_dir, "jll_lib_products"))
    prune_aux_dir(keys(bc.build_entries), ".toml", joinpath(bc.cache_dir, "sources"))
    prune_aux_dir(keys(bc.build_entries), ".toml", joinpath(bc.cache_dir, "dependency_versions"))
end


# Helper functions for using these cache entries
function BuildResult_cached(config::BuildConfig, entry::BuildCacheBuildEntry)
    return BuildResult_cached(config, entry.log_artifact, entry.env, entry.source_records, entry.dependency_versions)
end

function ExtractResult_cached(config::ExtractConfig, entry::BuildCacheExtractEntry)
    return ExtractResult_cached(config, entry.artifact, entry.log_artifact, entry.jll_lib_products, entry.runtime_requirements;
                                entry.components)
end
