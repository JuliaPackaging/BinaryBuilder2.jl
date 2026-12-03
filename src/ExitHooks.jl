# We explicitly order these operations to ensure that, e.g. all cleanups happen before
@kwdef struct ExitHooks
    # Things to save
    build_caches::Vector{BuildCache} = BuildCache[]

    # Things to cleanup
    universes::Vector{Universe} = Universe[]
    build_results::Vector{BuildResult} = BuildResult[]
    # Persist directories of builds, including those of builds that failed before a
    # `BuildResult` took them over
    persist_dirs::Vector{String} = String[]

    # Metas to check, to ensure that all build_hash'es were properly consumed
    build_metas::Vector{BuildMeta} = BuildMeta[]
end

Base.push!(eh::ExitHooks, bc::BuildCache) = push!(eh.build_caches, bc)
Base.push!(eh::ExitHooks, uni::Universe) = push!(eh.universes, uni)
Base.push!(eh::ExitHooks, br::BuildResult) = push!(eh.build_results, br)
Base.push!(eh::ExitHooks, meta::BuildMeta) = push!(eh.build_metas, meta)

"""
    atexit(eh::ExitHooks)

Perform cleanup of all objects registered with `eh`.  This is called automatically
at process exit, but can be eagerly called at any time.
"""
function Base.atexit(eh::ExitHooks; exit_process::Bool=true)
    for bc in eh.build_caches
        try
            save_cache(bc)
        catch e
            @warn("Unable to save cache", cache_dir=bc.cache_dir, exception=(e, catch_backtrace()))
        end
    end
    empty!(eh.build_caches)

    for uni in eh.universes
        try
            cleanup(uni)
        catch e
            @warn("Unable to cleanup universe", depot_path=uni.depot_path, exception=(e, catch_backtrace()))
        end
    end
    empty!(eh.universes)
    for br in eh.build_results
        try
            cleanup(br)
        catch e
            @warn("Unable to cleanup BuildResult", exception=(e, catch_backtrace()))
        end
    end
    empty!(eh.build_results)
    for dir in eh.persist_dirs
        try
            ispath(dir) && Sandbox.remove_persist(dir)
        catch e
            @warn("Unable to remove persist directory", dir, exception=(e, catch_backtrace()))
        end
    end
    empty!(eh.persist_dirs)

    for meta in eh.build_metas
        if length(meta.build_hash_list) != length(meta.build_hash_list_used)
            message = strip("""
            Not all build hashes provided were used:
            Depot path: $(meta.universe.depot_path)
            Provided: $(meta.build_hash_list)
            Consumed: $(meta.build_hash_list_used)

            This is either a bug in BinaryBuilder2, or a TOCTOU error.
            Could someone have registered a new dependency between scheduling and actual build?
            Use JULIA_DEBUG=BinaryBuilder2 to investigate.
            """)
            @error(message)

            if exit_process
                exit(1)
            end
        end
        if length(meta.package_hash_list) != length(meta.package_hash_list_used)
            message = strip("""
            Not all package hashes provided were used:
            Depot path: $(meta.universe.depot_path)
            Provided: $(meta.package_hash_list)
            Consumed: $(meta.package_hash_list_used)

            A package hash is used when its package is packaged from at least one extraction
            whose build was not skipped.
            Use JULIA_DEBUG=BinaryBuilder2 to investigate.
            """)
            @error(message)

            if exit_process
                exit(1)
            end
        end
    end
    empty!(eh.build_metas)
end

const get_exit_hooks = Base.OncePerProcess{ExitHooks}() do
    eh = ExitHooks()
    atexit() do
        atexit(eh)
    end
    return eh
end
