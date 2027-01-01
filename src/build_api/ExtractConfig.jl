using Sandbox, TreeArchival, Pkg, BinaryBuilderProducts, Artifacts, BinaryBuilderAuditor, Pkg, Infiltrator
using BinaryBuilderSources: resolution_platform

export ExtractConfig, extract!, AuditConfig

"""
    ExtractConfig

This structure holds the configuration of how the output of a build is arranged into
a final JLL.  This can be a complicated script, although most recipes are content with
just a few `mv` and `install` commands.  Note that any environment variables exported
during the build will be available in the extractions, and many automatically defined
variables are available for your use.
"""
struct ExtractConfig
    # The build result we're packaging up
    build::BuildResult

    # The extraction script that we're using to copy build results out into our artifacts
    script::String

    # The products that this package will ensure are available
    products::Vector{<:AbstractProduct}

    # The name of the JLL package these extracted products are destined for.
    jll_name::String

    # A `BuildResult` can actually contain multiple output prefixes; depending on how
    # many different toolchains with different targets you ask for.  Here, you must
    # declare which toolchain you want to extract from.  We will only allow access
    # to that particular prefix when extracting.  Usually, this is just something
    # like "target", and that gives access to what `$prefix` referred to within the
    # build environment, but in the event that there were multiple build toolchains,
    # and things were installed to `$host_prefix` or similar, this may instead be
    # "host" and the extraction script must extract from `$host_prefix`, not `$prefix`.
    target_spec::BuildTargetSpec

    # In most cases, the platform of the extraction is the platform of the build config,
    # but occasionally we want to do things like build compilers, so this can be a crossplatform.
    platform::AbstractPlatform

    # A list of extraction results that we rely upon; this is used when a single
    # build generates multiple extractions, and there is a dependency relationship
    # between the outputs (e.g. the LLVM build generates `Clang_jll` as well as
    # `libLLVM_jll`, and `clang` depends on `libLLVM`, even before `libLLVM_jll.jl`
    # has been packaged).
    inter_deps::Dict{String,<:Any}

    # Which audit passes run over the extracted artifact
    audit_config::AuditConfig

    # Timing
    to::TimerOutput

    # Our spec hash; we cache it because we may need to ask for it multiple times
    spec_hash::Ref{Union{Nothing,SHA1Hash}}

    function ExtractConfig(build::BuildResult,
                           script::AbstractString,
                           products::Vector{<:AbstractProduct};
                           jll_name::AbstractString = build.config.src_name,
                           target_spec::BuildTargetSpec = get_default_target_spec(build.config),
                           platform::AbstractPlatform = target_spec.platform.target,
                           inter_deps::Dict{String,<:Any} = Dict{String,Any}(),
                           audit_config::Union{AuditConfig,Function} = AuditConfig())
        return new(
            build,
            String(script),
            products,
            String(jll_name),
            target_spec,
            platform,
            inter_deps,
            resolve_audit_config(audit_config, platform),
            copy(build.config.to),
            Ref{Union{SHA1Hash,Nothing}}(nothing),
        )
    end
end
"""
    resolve_audit_config(audit_config, platform)

Returns the `AuditConfig` for an extraction on `platform`; `audit_config` is either
an `AuditConfig` or a function mapping the extraction's platform to one.
"""
resolve_audit_config(audit_config::AuditConfig, platform::AbstractPlatform) = audit_config
function resolve_audit_config(audit_config::Function, platform::AbstractPlatform)
    resolved = audit_config(platform)
    if !isa(resolved, AuditConfig)
        throw(ArgumentError("`audit_config` function returned a $(typeof(resolved)) for $(triplet(platform)), not an `AuditConfig`"))
    end
    return resolved
end

AbstractBuildMeta(config::ExtractConfig) = AbstractBuildMeta(config.build)
timer_output(config::ExtractConfig) = config.to
BuildConfig(config::ExtractConfig) = config.build.config

function Base.show(io::IO, config::ExtractConfig)
    build_config = BuildConfig(config)
    print(io, "ExtractConfig($(build_config.src_name), $(build_config.src_version), $(config.platform))")
end

function extract_spec_hash(build_hash::SHA1Hash, extract_script::String, products::Vector{<:AbstractProduct}, audit_config::AuditConfig = AuditConfig())
    # Similar to the `spec_hash()` definition for `BuildConfig`, we construct
    # a string in `hash_buffer` then hash it at the end for the final `spec_hash()`.
    hash_buffer = IOBuffer()

    println(hash_buffer, "[extraction_metadata]")
    println(hash_buffer, "  build_hash = $(build_hash)")
    println(hash_buffer, "  script_hash = $(SHA1Hash(sha1(extract_script)))")
    println(hash_buffer, "[products]")
    for product in sort(products; by = p->p.varname)
        println(hash_buffer, "  $(product.varname) = $(product.paths)")
        if hasfield(typeof(product), :aliases) && !isempty(product.aliases)
            println(hash_buffer, "  $(product.varname).aliases = $(product.aliases)")
        end
        archive = isa(product, LibraryProduct) ? product.static :
                  isa(product, StaticLibraryProduct) ? product : nothing
        if archive !== nothing
            deps = archive.deps === nothing ? nothing : ["$(d.pkg):$(d.varname)" for d in archive.deps]
            println(hash_buffer, "  $(product.varname).static = $(archive.paths); deps = $(deps); system_deps = $(archive.system_deps)")
        end
    end
    # The components that `assign_components!()` will split this extraction into
    if any(p -> (isa(p, LibraryProduct) && p.static !== nothing) || isa(p, StaticLibraryProduct), products)
        println(hash_buffer, "[components]")
        println(hash_buffer, "  static")
    end

    # Only a non-default audit config is hashed, so that default extractions keep their hashes
    disabled = BinaryBuilderAuditor.disabled_passes(audit_config)
    extra_system_libraries = sort(audit_config.extra_system_libraries)
    if !isempty(disabled) || !isempty(extra_system_libraries)
        println(hash_buffer, "[audit]")
        println(hash_buffer, "  disabled_passes = $(disabled)")
        println(hash_buffer, "  extra_system_libraries = $(extra_system_libraries)")
    end

    # I think we probably don't need to be sensitive to these, since they're only used in packaging?
    # println(hash_buffer, "[inter_deps]")
    # for config in inter_dep_configs
    #     println(hash_buffer, "  $(config.name) - $(spec_hash(config))")
    # end

    hash_buffer = String(take!(hash_buffer))
    @debug("ExtractConfig hash buffer:\n$(hash_buffer)")
    return SHA1Hash(sha1(hash_buffer))
end
function BinaryBuilderSources.spec_hash(config::ExtractConfig; force_recompute::Bool = false)
    if config.spec_hash[] !== nothing && !force_recompute
        return config.spec_hash[]::SHA1Hash
    end

    build_hash = spec_hash(config.build.config; force_recompute)
    config.spec_hash[] = extract_spec_hash(build_hash, config.script, config.products, config.audit_config)
    return config.spec_hash[]::SHA1Hash
end

function runshell(config::ExtractConfig; output_dir::String=mktempdir(builds_dir(".")), shell::Cmd = `/bin/bash`)
    mktempdir() do scratch_dir
        sandbox_config = SandboxConfig(config, output_dir; scratch_dir, save_env=false)
        run(config.build.exe, sandbox_config, ignorestatus(shell))
    end
end

"""
    SandboxConfig(config::ExtractConfig, output_dir, mounts = copy(config.build.mounts); scratch_dir = mktempdir(), kwargs...)

Build the sandbox configuration for running `config`'s extraction script, which writes
its output to `output_dir`.  The empty `\${prefix}` overlay and the extraction's metadir
are created inside `scratch_dir`; callers that run the sandbox to completion should pass
a `scratch_dir` they remove afterwards (e.g. from `mktempdir() do ... end`).
"""
function SandboxConfig(config::ExtractConfig, output_dir::String, mounts = copy(config.build.mounts);
                       scratch_dir::String = mktempdir(), @nospecialize(kwargs...))
    # We're going to alter the mounts of the build a bit for extraction.
    # First, we're going swap out any mounts for deployed sources in `${prefix}`
    # This results in `${prefix}` containing only the files that were added by our build
    # We drop any prefixes that do not match our `target_spec`.
    target_dest = target_prefix(config.target_spec)
    mounts = filter(mounts) do (dest, _)
        !startswith(dest, "/workspace/destdir/")
    end
    mounts[target_dest] = MountInfo(mkdir(joinpath(scratch_dir, "prefix")), MountType.OverlayedReadOnly)

    # Insert a new metadir
    # We want to copy the metadir from the BuildConfig and add our own
    # extraction script.  We copy here so that bash history and whatnot is preserved,
    # but unique for this extraction config.
    metadir = joinpath(scratch_dir, "metadir")
    cp(mounts[metadir_prefix()].host_path, metadir)

    extract_script_path = joinpath(metadir, "extract_script.sh")
    open(extract_script_path, write=true) do io
        println(io, "#!/bin/bash")
        println(io, "set -euo pipefail")
        println(io, "source $(scripts_prefix())/save_env_hook")
        println(io, "source $(scripts_prefix())/extraction_utils")
        println(io, config.script)
        println(io, "auto_install_license")
        println(io, "exit 0")
    end
    chmod(extract_script_path, 0o755)

    mounts[metadir_prefix()] = MountInfo(metadir, MountType.Overlayed)

    # Insert our extraction dir, which is a ReadWrite mount,
    # allowing us to pull the result back out from the overlay nest.
    mounts["/workspace/extract"] = MountInfo(output_dir, MountType.ReadWrite)

    # Insert some more environment variables on top of what was defined by the build config
    env = copy(config.build.config.env)
    env["extract_dir"] = "/workspace/extract"
    env["BB_WRAPPERS_VERBOSE"] = "true"
    env["BB_SAVE_ENV"] = "false"
    return SandboxConfig(config.build.config, mounts; env, kwargs...)
end

function has_jll_toml(d::JLLSource; depot::String)
    pkg_dir = BinaryBuilderSources.JLLPrefixes.with_depot_path(() -> pkgdir(d), depot)
    return pkg_dir !== nothing && isfile(joinpath(pkg_dir, "JLL.toml"))
end

"""
    load_dep_jllinfos(config::ExtractConfig)

The `JLLInfo`s of the target's runtime `dependencies`, as resolved in its prefix, which the
generated JLL depends on.  Its `build_time_dependencies` are installed into the same prefix
but don't ship with the JLL, so the audit doesn't resolve our libraries' links to them.

Returns a list of `(jll_info, platform)` tuples, where `platform` is the platform that the
dependency was resolved for.
"""
function load_dep_jllinfos(config::ExtractConfig)
    build_config = config.build.config
    meta = AbstractBuildMeta(config)
    jll_infos = Tuple{JLLInfo,AbstractPlatform}[]
    prefix_alias = target_prefix(config.target_spec)
    runtime_deps = Set((d.package.name, d.target) for d in config.target_spec.dependencies if isa(d, JLLSource))
    for d in build_config.source_trees[prefix_alias]
        if isa(d, JLLSource) && (d.package.name, d.target) ∈ runtime_deps &&
           platforms_match(d.platform, host_if_crossplatform(config.platform))
            # A JLL built by BinaryBuilder 1 (most of General, today) has no JLL.toml.
            # The audit cannot map our products' libraries to its libraries, which
            # only matters if we link against it.
            if !has_jll_toml(d; depot=meta.universe.depot_path)
                @warn("Dependency was not built by BinaryBuilder2 (no JLL.toml); the audit ignores it", dep=d.package.name)
                continue
            end
            jll_info = try
                parse_toml_dict(d; depot=meta.universe.depot_path)
            catch
                @error("Unable to parse JLLInfo TOML dict for dependency", dep=d)
                rethrow()
            end
            push!(jll_infos, (jll_info, resolution_platform(d)))
        end
    end
    return jll_infos
end


@trace_function args=(src_name=config.build.config.src_name, platform=string(config.platform)) function BinaryBuilderAuditor.audit!(config::ExtractConfig, artifact_dir::String; verbose::Bool = AbstractBuildMeta(config).verbose, kwargs...)
    build_config = config.build.config
    meta = AbstractBuildMeta(config)
    prefix_alias = target_prefix(config.target_spec)
    # Load JLLInfo structures for each dependency
    dep_jll_infos = with_trace(config, "bb2.load_dep_jllinfos") do
        load_dep_jllinfos(config)
    end
    platform = host_if_crossplatform(config.platform)

    # Get libraries for all JLL dependencies
    get_library_products(jart::JLLBuildInfo) = filter((x)->isa(x, JLLLibraryProduct) || isa(x, JLLStaticLibraryProduct), jart.products)
    get_library_products(jll::JLLInfo, platform::AbstractPlatform) = get_library_products(select_platform(jll, platform))
    deps = Dict{Symbol,AuditDependencyInfo}()
    for (dep, dep_platform) in dep_jll_infos
        deps[Symbol(dep.name, "_jll")] = AuditDependencyInfo(get_library_products(dep, dep_platform))
    end
    # Get libraries for all inter-dependencies
    for (inter_dep_name, inter_dep) in config.inter_deps
        deps[Symbol(inter_dep_name, "_jll")] = AuditDependencyInfo(inter_dep.audit_result.jll_lib_products)
    end
    return with_trace(config, "bb2.audit_passes") do; audit!(
        artifact_dir,
        config.products,
        AuditInfo(deps);
        prefix_alias,
        env = config.build.env,
        platform,
        # Check the binaries against the OS version that packaging records for this platform
        os_version = os_version(host_if_crossplatform(add_os_version(config.platform, config.target_spec))),
        config = config.audit_config,
        kwargs...
    ); end
end

"""
    assign_components!(products)

Choose the component that each of `products` is split into, updating them in place.
Static archives go in `static`; everything else stays in the main artifact.
"""
function assign_components!(products::Vector{<:AbstractJLLProduct})
    for (i, p) in enumerate(products)
        if isa(p, JLLStaticLibraryProduct)
            products[i] = JLLStaticLibraryProduct(p.varname, p.path; p.deps, p.system_deps, component = "static")
        end
    end
    return products
end

artifact_description(p::AbstractJLLProduct) =
    component_name(p) === nothing ? "the main artifact" : "the '$(component_name(p))' artifact"

"""
    split_components!(artifact_dir, products)

Move the products that belong to a component, and any symlinks to them, out of
`artifact_dir` into an artifact per component.  Returns the hash of each, by name.
Throws, before moving anything, if a component's product is missing or if products that
belong to different artifacts are the same file.
"""
function split_components!(artifact_dir::String, products::Vector{<:AbstractJLLProduct})
    real_artifact_dir = realpath(artifact_dir)
    resolve(path) = relpath(realpath(path), real_artifact_dir)

    # Each file must belong to exactly one artifact
    owners = Dict{String,AbstractJLLProduct}()
    for p in products
        path = joinpath(artifact_dir, p.path)
        if !ispath(path)
            component_name(p) === nothing && continue
            throw(ArgumentError("Product '$(p.varname)' belongs to $(artifact_description(p)), but '$(p.path)' does not exist"))
        end
        owner = get!(owners, resolve(path), p)
        if component_name(owner) != component_name(p)
            throw(ArgumentError("Products '$(owner.varname)' and '$(p.varname)' both resolve to '$(resolve(path))', but belong to $(artifact_description(owner)) and $(artifact_description(p)) respectively; declare only one of them"))
        end
    end

    # Resolve every symlink before moving anything
    files_by_component = Dict{String,Vector{String}}()
    for (root, _, files) in walkdir(artifact_dir), f in files
        path = joinpath(root, f)
        ispath(path) || continue # dangling symlink
        owner = get(owners, resolve(path), nothing)
        component = owner === nothing ? nothing : component_name(owner)
        if component !== nothing
            push!(get!(Vector{String}, files_by_component, component), relpath(path, artifact_dir))
        end
    end

    components = Dict{String,SHA1Hash}()
    for (component, rel_paths) in files_by_component
        components[component] = SHA1Hash(Pkg.Artifacts.create_artifact() do component_dir
            for rel_path in rel_paths
                mkpath(dirname(joinpath(component_dir, rel_path)))
                mv(joinpath(artifact_dir, rel_path), joinpath(component_dir, rel_path))
            end
        end)
    end
    return components
end

# The products that the auditor doesn't translate (everything but libraries)
function nonlibrary_products(config::ExtractConfig, artifact_dir::String)
    return AbstractJLLProduct[
        # Convert from ExecutableProduct/FileProduct to JLLProduct types
        AbstractJLLProduct(
            product,
            artifact_dir;
            # Use the environment block from our BuildResult to locate them
            env=config.build.env,
            # If we've built some kind of compiler, look for binaries
            # that match the host platform.
            platform=host_if_crossplatform(config.platform)
        )
        for product in config.products if !isa(product, LibraryProduct) && !isa(product, StaticLibraryProduct)
    ]
end

function find_unlocatable_products(config::ExtractConfig, prefix)
    unlocatable_products = []
    function check(product)
        if locate(product, prefix;
                  env=config.build.env,
                  platform=host_if_crossplatform(config.platform)) === nothing
            push!(unlocatable_products, product)
        end
    end
    for product in config.products
        check(product)
        if isa(product, LibraryProduct) && product.static !== nothing
            check(product.static)
        end
    end
    return unlocatable_products
end

@trace_function args=(src_name=config.build.config.src_name, platform=string(config.platform)) function extract!(config::ExtractConfig;
                  disable_cache::Bool = !build_cache_enabled(AbstractBuildMeta(config)),
                  debug_modes = config.build.config.meta.debug_modes,
                  verbose::Bool = AbstractBuildMeta(config).verbose)
    local artifact_hash, run_status, run_exception, collector
    components = Dict{String,SHA1Hash}()
    audit_result = nothing
    jll_lib_products = AbstractJLLProduct[]
    build_config = BuildConfig(config)
    meta = AbstractBuildMeta(config)
    meta.extractions[config] = nothing

    # If we're asking for a dry run, skip out
    if should_skip(config, verbose)
        result = ExtractResult_skipped(config)
        meta.extractions[config] = result
        return result
    end

    # Hit our build cache and see if we've already done this exact extraction.
    if !disable_cache
        _, extract_entry = get(meta.build_cache, config)
        if extract_entry !== nothing
            trace_event(meta, "bb2.extract_cache_hit"; args=(extract_hash=string(spec_hash(config)),))
            if verbose
                extract_hash = spec_hash(config)
                build_hash = spec_hash(config.build.config)
                @info("Extraction cached", config, extract_hash, build_hash, path=artifact_path(extract_entry.artifact))
            end
            try
                result = ExtractResult_cached(config, extract_entry)
                export_archive(result)
                meta.extractions[config] = result
                return result
            catch exception
                @error("Error while reading from build cache", exception=(exception, catch_backtrace()))
            end
        else
            extract_hash = spec_hash(config)
            build_hash = spec_hash(config.build.config)
            trace_event(meta, "bb2.extract_cache_miss"; args=(extract_hash=string(extract_hash), build_hash=string(build_hash)))
            @debug("Extraction not cached", config, extract_hash, build_hash)
        end
    end

    if "extract-start" ∈ debug_modes
        @warn("Launching debug shell")
        runshell(config)
    end

    extract_log_io = IOBuffer()
    with_trace(config, "bb2.extract_artifact"; timer_name="extract") do
        in_universe(meta.universe) do env
            artifact_hash = Pkg.Artifacts.create_artifact() do artifact_dir
                mktempdir() do scratch_dir
                    sandbox_config, collector = sandbox_and_collector(extract_log_io, config, artifact_dir; verbose, scratch_dir)
                    with_trace(config, "bb2.extract_script"; args=(script="extract_script.sh",)) do
                        run_status, run_exception = run_trycatch(config.build.exe, sandbox_config, `$(metadir_prefix())/extract_script.sh`)
                    end
                end

                # Run over the extraction result, ensure that all products can be located:
                if run_status == :success
                    unlocatable_products = with_trace(config, "bb2.find_unlocatable_products") do
                        find_unlocatable_products(config, artifact_dir)
                    end
                    if length(unlocatable_products) > 0
                        @error("""
                            Unable to locate $(length(unlocatable_products)) products!
                            names: $(join([p.varname for p in unlocatable_products], ", "))
                            Running again with debugging enabled, then erroring out!
                            """,
                            platform=host_if_crossplatform(config.platform),
                            run_status,
                        )

                        withenv("JULIA_DEBUG" => "all") do
                            find_unlocatable_products(config, artifact_dir)
                        end
                        run_status = :failed
                    end
                end

                if run_status == :success
                    # Before the artifact is sealed, we run our audit passes, as they may alter the binaries, but only if the extraction was successful
                    try
                        audit_result = audit!(config, artifact_dir)
                        jll_lib_products = audit_result.jll_lib_products
                        if !success(audit_result)
                            @error("Audit failed, Running again with debugging enabled, then erroring out!")
                            show(audit_result)
                            withenv("JULIA_DEBUG" => "all") do
                                audit!(config, artifact_dir)
                            end
                            run_status = :failed
                        end
                    catch exception
                        # this shouldn't happen, but there's a lot going on in the audit, so let's be defensive
                        @error("Audit errored", exception=(exception, catch_backtrace()))
                        run_status = :errored
                        run_exception = exception
                    end
                end

                # Split out the components only now, as the audit needs to see the whole tree
                if run_status == :success
                    try
                        assign_components!(jll_lib_products)
                        components = split_components!(artifact_dir, [jll_lib_products; nonlibrary_products(config, artifact_dir)])
                    catch exception
                        @error("Unable to split out components", exception=(exception, catch_backtrace()))
                        run_status = :errored
                        run_exception = exception
                    end
                end
            end
        end
    end

    # Wait for our output collector to finish, then take the IO output
    wait(collector)
    extract_log = String(take!(extract_log_io))

    # Generate "log" artifact that will later be packaged up.
    log_artifact_hash = with_trace(config, "bb2.extract_log_artifact") do; in_universe(meta.universe) do env
        Pkg.Artifacts.create_artifact() do artifact_dir
            open(joinpath(artifact_dir, "$(build_config.src_name)-extract.log"); write=true) do io
                write(io, extract_log)
            end
            if audit_result !== nothing
                open(joinpath(artifact_dir, "$(build_config.src_name)-audit.log"); write=true) do io
                    show(io, audit_result)
                end
            end
        end
    end; end

    result = ExtractResult(
        config,
        run_status,
        run_exception,
        artifact_hash,
        log_artifact_hash,
        audit_result,
        jll_lib_products,
        run_status == :success ? audit_result.runtime_requirements : nothing,
        extract_log;
        components,
    )
    if run_status == :success
        put!(meta.build_cache, result)
        export_archive(result)
    end
    meta.extractions[config] = result
    if "extract-stop" ∈ debug_modes || ("extract-error" ∈ debug_modes && run_status != :success)
        @warn("""
        Dropping into Julia REPL, variables of interest include `meta::BuildMeta`, `config::ExtractConfig` and `result::ExtractResult`
        Use `runshell(result; verbose)` to enter debug shell within extraction environment.
        """)
        @infiltrate
    end
    return result
end
