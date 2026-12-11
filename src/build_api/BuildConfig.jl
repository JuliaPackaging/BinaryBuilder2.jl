using Base.BinaryPlatforms
using TimerOutputs, Sandbox, BinaryBuilderToolchains
using BinaryBuilderToolchains: gcc_platform, platform, path_appending_merge
using Pkg.Types: PackageSpec
import BinaryBuilderSources: prepare, deploy
using MultiHashParsing, SHA, OutputCollectors, Infiltrator
import Base: PipeEndpoint

export BuildConfig, build!, cleanup


"""
    BuildConfig

This structure holds all of the inputs that are needed to generate a build of a software
project in the build environment.  Things such as the project name, the list of sources,
the build script, the dependencies, etc... are all listed within this structure.  Once
the user calls `build!()`, each `BuildConfig` will get a `BuildResult` packed into the
overall `BuildMeta` object.
"""
struct BuildConfig
    # The BuildMeta object that controls all manner of things about the build.
    meta::AbstractBuildMeta

    # The name of the package being built.  This is exported as an environment variable during build
    # so that internal tooling such as "install_license" can install into intelligent paths.
    src_name::String

    # The source version; this may not be what the resultant JLL gets published under, but it will
    # be recorded as metadata in the JLL itself.  We store this as a string because upstream version
    # numbers aren't always VersionNumber-compatible, and we want to store the precise upstream version.
    # If no explicit `version_series` is given in the packaging step, we will attempt to parse this
    # version as a `VersionNumber` and use its `major.minor` as the version series to publish under.
    src_version::String

    # AbstractSources that must be installed in the build environment.
    # Contains sources, host dependencies, target dependencies, and toolchains.
    # Organized by installation prefix (e.g. `/opt/$(triplet)` for toolchains,
    # `/workspace/srcdir` for sources, `/workspace/destdir/$(triplet)` for dependencies, etc...)
    source_trees::Dict{String,Vector{AbstractSource}}
    env::Dict{String,String}

    # Bash script that will perform the actual build itself
    script::String

    # In general, `toolchains` will have only a single entry, because
    # we will be building a library to run on a particular machine.  However, we
    # fully support building more complex projects, such as compilers that are
    # made on the `build` machine, to run on the `host` machine, to themselves
    # build things for the `target` machine.  In such a situation, we need
    # toolchains for both the `host` and `target` present (and likely `build` too,
    # if there's any bootstrapping to be done).  This dictionary maps from `name`
    # (such as "host" or "target") to groups of toolchains.  See the comments in
    # `split_toolchains()` for more.
    target_specs::Vector{BuildTargetSpec}

    # We're going to store all sorts of timing information about our build in here
    to::TimerOutput

    # Our spec hash; we cache it because we may need to ask for it multiple times
    spec_hash::Ref{Union{Nothing,SHA1Hash}}

    # If we know we came from a build_tarballs.jl script, record the path here.
    build_script_path::Union{Nothing,String}

    function BuildConfig(meta::AbstractBuildMeta,
                         src_name::AbstractString,
                         src_version::Union{VersionNumber, String},
                         sources::Vector,
                         target_specs::Vector{BuildTargetSpec},
                         script::AbstractString;
                         build_script_path::Union{AbstractString,Nothing} = nothing,
                         @nospecialize(kwargs...),
                         )
        sources = Vector{AbstractSource}(sources)
        if count(bts -> :native ∈ bts.flags, target_specs) != 1
            throw(ArgumentError("Invalid `target_specs`, must have exactly one marked as `:native`!"))
        end
        host = get_host_target_spec(target_specs).platform.host

        # Cache key for our metadir generated source, it is sensitive to the BB2 hash and the script itself
        function metadir_cache_key(script)
            hash = sha1(string(
                bytes2hex(bb_package_treehashes()["BinaryBuilder2"].hash),
                script,
            ))
            return string("BB2-", bytes2hex(hash), "-metadir")
        end

        # Dependencies for each target's prefix
        target_deps = [target_prefix(bts) => vcat(bts.dependencies, bts.build_time_dependencies) for bts in target_specs]
        source_trees = Dict{String,Vector{AbstractSource}}(
            # Target dependencies
            target_deps...,
            # The actual sources we're gonna build
            source_prefix() => sources,

            # BB shell scripts
            scripts_prefix() => [DirectorySource(
                joinpath(Base.pkgdir(@__MODULE__), "share", "bash_scripts"),
            )],

            # Licenses
            "/usr/share/licenses" => [DirectorySource(
                joinpath(Base.pkgdir(@__MODULE__), "share", "licenses"),
            )],

            # Metadata such as our build script
            metadir_prefix() => [GeneratedSource(metadir_cache_key(script)) do out_dir
                # Generate a `.bashrc` that contains all sorts of `source` statements and whatnot
                bashrc_path = joinpath(out_dir, ".bashrc")
                open(bashrc_path; write=true) do io
                    println(io, "#!/bin/bash")
                    println(io, "export PATH=$(scripts_prefix())/bin:\${PATH}")
                    println(io, "source $(scripts_prefix())/shell_customization")

                    # Always keep this one last, since it starts saving bash history from that point on.
                    println(io, "source $(scripts_prefix())/save_env_hook")
                end
                chmod(bashrc_path, 0o755)

                script_path = joinpath(out_dir, "build_script.sh")
                open(script_path, write=true) do io
                    println(io, "#!/bin/bash")
                    println(io, "set -euo pipefail")
                    println(io, "source $(metadir_prefix())/.bashrc")

                    # Save history on every DEBUG invocation
                    println(io, "trap save_history DEBUG")
                    println(io, script)

                    # Turn history saving off so that we don't see `exit 0`
                    println(io, "trap - DEBUG")
                    println(io, "exit 0")
                end
                chmod(script_path, 0o755)
            end]
        )


        ## Environment setup
        env = Dict{String,String}(
            "bb_toolchain_names" => join([bts.name for bts in target_specs], " "),
        )
        for bts in target_specs
            env, source_trees = apply_toolchains(bts, env, source_trees)
        end

        # Deduplicate JLLs; we tend to have a lot of duplicates, this ensures that
        # versions are consistent within a single prefix, and that we don't waste
        # time deploying the same JLL over and over again to the same prefix.
        # (Zlib_jll, I'm looking at you, you desirable little chap).
        for (prefix, sources) in source_trees
            jlls = JLLSource[s for s in sources if isa(s, JLLSource)]
            non_jlls = [s for s in sources if !isa(s, JLLSource)]
            jlls = deduplicate_jlls(jlls)
            source_trees[prefix] = [non_jlls..., jlls...]
        end

        env = path_appending_merge(env, Dict(
            # Things to work well with a shell
            "PATH" => "/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin",
            "TERM" => "screen-256color",
            "TERMINFO" => "/lib/terminfo",
            "WORKSPACE" => "/workspace",
            "HISTFILE" => "$(metadir_prefix())/.bash_history",
            "HOME" => metadir_prefix(),
            "MACHTYPE" => "$(triplet(gcc_platform(host)))",

            # Misc. pieces of information
            "BB_PRINT_COMMANDS" => "true",
            "nproc" => get(ENV, "BINARYBUILDER_NPROC", string(Sys.CPU_THREADS)),
            "SRC_NAME" => src_name,

            # ccache
            "CCACHE_DIR" => "/var/cache/ccache",
            "CCACHE_STATSLOG" => "$(metadir_prefix())/ccache-statslog",
        ))

        return new(
            meta,
            string(src_name),
            string(src_version),
            source_trees,
            env,
            string(script),
            target_specs,
            TimerOutput(),
            Ref{Union{SHA1Hash,Nothing}}(nothing),
            build_script_path === nothing ? nothing : string(build_script_path),
        )
    end
end

AbstractBuildMeta(config::BuildConfig) = config.meta
timer_output(config::BuildConfig) = config.to
get_host_target_spec(config::BuildConfig) = get_host_target_spec(config.target_specs)
function get_target_spec(config::BuildConfig, name::String)
    for bts in config.target_specs
        if bts.name == name
            return bts
        end
    end
    return nothing
end

function target_platform_string(config::BuildConfig)
    function is_canadian()
        return length(config.target_specs) == 3 &&
               get_target_spec(config, "build") !== nothing &&
               get_target_spec(config, "host") !== nothing &&
               get_target_spec(config, "target") !== nothing
    end
    host = get_host_target_spec(config.target_specs).platform.host
    if length(config.target_specs) == 2
        idx = findfirst(bts -> :native ∉ bts.flags, config.target_specs)
        target = config.target_specs[idx].platform.target
        return string(triplet(host), " => ", triplet(target))
    elseif is_canadian()
        # Canuck mode oot and aboot.  Only the bravest souls,
        # Tim Horton's in hand, will attempt a build like this.
        return string(
            triplet(get_target_spec_by_name(config, "build").platform.target),
            " => ",
            triplet(get_target_spec_by_name(config, "host").platform.target),
            " => ",
            triplet(get_target_spec_by_name(config, "target").platform.target),
        )
    else
        # Science has gone too far!
        return string(triplet(host), " => ?")
    end
end
get_default_target_spec(config::BuildConfig) = get_default_target_spec(config.target_specs)
get_target_spec_by_name(config::BuildConfig, name::String) = get_target_spec_by_name(config.target_specs, name)

function Base.show(io::IO, config::BuildConfig)
    print(io, "BuildConfig($(config.src_name), $(config.src_version), $(target_platform_string(config)))")
end

function BinaryBuilderSources.spec_hash(config::BuildConfig; force_recompute::Bool = false)
    if config.spec_hash[] !== nothing && !force_recompute
        return config.spec_hash[]::SHA1Hash
    end

    with_trace(config, "bb2.spec_hash"; args=(src_name=config.src_name,)) do
        depot = depot_path(AbstractBuildMeta(config).universe)
        registries = Pkg.Registry.reachable_registries(; depots=[depot])
        # We will collect all information as a string (including hashes of dependencies)
        # and then hash that whole thing to generate our content-hash.
        hash_buffer = IOBuffer()

        # Metadata about the build itslef,
        println(hash_buffer, "[build_metadata]")
        println(hash_buffer, "  script_hash = $(SHA1Hash(sha1(config.script)))")

        # A section on our targets
        println(hash_buffer, "[target_specs]")
        for bts in config.target_specs
            println(hash_buffer, "  $(bts.name): ", triplet(bts.platform))
        end

        # First, a section on source trees (e.g. all dependencies, toolchains, etc...)
        println(hash_buffer, "[source_trees]")
        for prefix in sort(collect(keys(config.source_trees)))
            deps = config.source_trees[prefix]
            println(hash_buffer, "  $(prefix) = $(spec_hash(deps; registries))")

            # For debugging build cache issues
            source_str(gs::GitSource) = "GitSource: $(gs.target)"
            source_str(ds::DirectorySource) = "DirectorySource: $(ds.target)"
            source_str(gs::GeneratedSource) = "GeneratedSource: $(gs.ds.target)"
            source_str(js::JLLSource) = "JLLSource $(js.package.name) $(js.target)"
            source_str(as::ArchiveSource) = "ArchiveSource: $(source(as)) $(as.target)"
            source_str(fs::FileSource) = "FileSource: $(source(fs)) $(fs.target)"
            for dep in deps
                println(hash_buffer, "    - $(source_str(dep)) $(spec_hash(dep; registries))")
            end
        end

        # Next, the subset of the environment that includes all `BinaryBuilder*` packages
        # and anything with the name `JLL` in it:
        println(hash_buffer, "[environment]")
        package_treehashes = bb_package_treehashes()
        for pkg_name in sort(collect(keys(package_treehashes)))
            println(hash_buffer, "  $(pkg_name) v$(package_treehashes[pkg_name].version) = $(package_treehashes[pkg_name].hash)")
        end

        hash_buffer = String(take!(hash_buffer))
        @debug("BuildConfig hash buffer:\n$(hash_buffer)")
        config.spec_hash[] = SHA1Hash(sha1(hash_buffer))

        # Add `bb_build_identifier` to our environment which is primarily used
        # as the hostname in our vscode tunnel to `bb2.cflo.at`.
        config.env["bb_build_identifier"] = string(
            config.src_name,
            "-v",
            config.src_version,
            "-",
            bytes2hex(config.spec_hash[])[1:8],
        )
    end

    return config.spec_hash[]::SHA1Hash
end

# Helpers so I don't have to hard-code paths everywhere
host_prefix() = "/usr/local"
source_prefix() = "/workspace/srcdir"
scripts_prefix() = "/workspace/scripts"
metadir_prefix() = "/workspace/metadir"

# Helper function to better control when we download all our deps
# Ideally, this would be paralellized somehow.
@trace_function args=(src_name=config.src_name,) function prepare(config::BuildConfig; verbose::Bool = false)
    for (prefix, deps) in config.source_trees
        prepare_source_tree(config, prefix, deps; verbose)
    end
end

"""
    source_records(config::BuildConfig)

The `JLLSourceRecord`s (URL and content hash) of the sources mounted in
`/workspace/srcdir`.  These must already be `prepare()`'ed.
"""
function source_records(config::BuildConfig)
    return JLLSourceRecord[JLLSourceRecord(s) for s in config.source_trees[source_prefix()]]
end

"""
    resolved_dependency(config::BuildConfig, jll::JLLSource)

The `JLLSource` that actually gets resolved and installed for `jll`, one of the default
target's `dependencies`: `deduplicate_jlls()` may have replaced it in the target
prefix's source tree.
"""
function resolved_dependency(config::BuildConfig, jll::JLLSource)
    for src in config.source_trees[target_prefix(get_default_target_spec(config))]
        if isa(src, JLLSource) && src.package.name == jll.package.name && src.target == jll.target
            return src
        end
    end
    return jll
end

"""
    dependency_versions(config::BuildConfig)

The versions that the default target's JLL dependencies resolved to, by package name.
These must already be `prepare()`'ed.  Packaging derives the JLL's compat bounds for
them from these, see `JLLPackageDependencies()`.
"""
function dependency_versions(config::BuildConfig)
    versions = Dict{String,VersionNumber}()
    for jll in get_default_target_spec(config).dependencies
        isa(jll, JLLSource) || continue
        version = resolved_dependency(config, jll).package.version
        if isa(version, VersionNumber)
            versions[jll.package.name] = version
        end
    end
    return versions
end

"""
    prepare_source_tree(config::BuildConfig, prefix::String, deps = config.source_trees[prefix])

`prepare()` (download, clone, resolve, ...) the sources of one of `config`'s source
trees.  `prepare(config)` does this for every tree before a build; packaging a build
that came out of the build cache uses it to fetch just the `/workspace/srcdir` sources,
whose `content_hash()` gets recorded in the JLL.
"""
function prepare_source_tree(config::BuildConfig, prefix::String,
                             deps::Vector{<:AbstractSource} = config.source_trees[prefix];
                             verbose::Bool = false)
    universe = config.meta.universe
    depot = depot_path(universe)
    registries = Pkg.Registry.reachable_registries(; depots=[depot])
    disable_jll_cache = "jll" ∈ config.meta.disabled_caches
    # We install different source trees in different environments.
    with_trace(config, "bb2.prepare_source_tree"; timer_name=prefix, args=(prefix=prefix,)) do
        mktempdir() do project_dir
            # We have some special magic to work here; oftentimes, when we perform
            # multiple builds within the same universe, we do so because we want to
            # make use of a previous build in a new one.  To effect this, we copy
            # our universe's environment in to all of our source trees, so that
            # if we build, e.g. `Zlib_jll`, we use that `Zlib_jll` for everything
            # in the rest of the build.
            with_trace(config, "bb2.copy_universe_env"; to=nothing) do
                cp(dirname(environment_path(universe)), project_dir; force=true)
            end
            # This verbose needs like a `verbose = verbose_level >= 2` or something
            prepare(deps;
                verbose=false,
                force=disable_jll_cache,
                project_dir,
                registries,
                depot,
                to=config.to,
            )
        end
    end
end

"""
    deploy_atomically(f, host_path::String)

Populate the content-addressed directory `host_path` by calling `f(staging_path)`
on a fresh staging directory next to it, then renaming the staging directory
into place (see `atomic_write()`).  Concurrent callers (in this or other
processes) never write into the same directory: if `host_path` is already
populated, nothing is done, and if another caller wins the race to rename, our
staging copy is discarded.  An existing `host_path` that another build may be
using as an overlay lower dir is never replaced; in particular an empty
deployment leaves an existing empty `host_path` in place.  A deployment that
fails partway never becomes visible at `host_path`.

The deployed directory gets the permissions `mkdir` gives under the current
umask, so it can serve as an overlay lower dir.
"""
function deploy_atomically(f::Function, host_path::String)
    if isdir(host_path) && !isempty(readdir(host_path))
        return host_path
    end
    return atomic_write(f, host_path; directory=true)
end

@trace_function args=(src_name=config.src_name,) function deploy(config::BuildConfig; verbose::Bool = false)
    # Ensure the `config` has been prepared
    prepare(config; verbose)

    # Assemble mounts into this dictionary
    mounts = Dict{String,Sandbox.Mount}(
        "/var/cache/ccache" => Bind(ccache_cache("ccache"); writable=true),
    )
    deployed = Dict{String,String}()

    # Key our deployment directories off of the same universe repository
    registries = Pkg.Registry.reachable_registries(; depots=[depot_path(config.meta.universe)])
    for (idx, (prefix, srcs)) in enumerate(config.source_trees)
        srcs_hashes = with_trace(config, "bb2.source_tree_spec_hash"; to=nothing, args=(prefix=prefix,)) do
            bytes2hex.(spec_hash.(srcs; registries))
        end
        combined_hash = bytes2hex(sha1(string(srcs_hashes)))
        host_path = builds_dir(string(idx, "-", combined_hash))
        @debug("BuildConfig source", prefix, srcs_hashes, combined_hash)
        mounts[prefix] = Overlay(host_path)
        deployed[prefix] = host_path

        with_trace(config, "bb2.deploy_source_tree"; timer_name=prefix, args=(prefix=prefix,)) do
            deploy_atomically(host_path) do staging_path
                deploy(srcs, staging_path)
            end
        end
    end

    # Layer the dynamic loader configuration that the `HostToolsToolchain` generates for
    # its runtime libraries onto the rootfs's `/etc`.  Like the rootfs, `/etc` is an
    # overlay whose changes persist for the whole build, so `ldconfig` can rebuild the
    # cache and later runs (e.g. the extraction) see the rebuilt cache.
    layers = String[]
    for bts in config.target_specs, toolchain in bts.toolchains
        isa(toolchain, HostToolsToolchain) || continue
        prefix = toolchain_prefix(bts, toolchain)
        layer = joinpath(deployed[prefix], BinaryBuilderToolchains.LOADER_CONFIG_DIR)
        isdir(layer) && push!(layers, layer)
    end
    if length(layers) > 1
        throw(ArgumentError("Only one `HostToolsToolchain` may provide the loader configuration, found $(length(layers))"))
    end
    if !isempty(layers)
        mounts["/etc"] = Overlay([only(layers), joinpath(build_rootfs(config), "etc")])
    end
    return mounts, deployed
end

import Sandbox: SandboxConfig

# The rootfs that builds run in, for the build's host platform
build_rootfs(config::BuildConfig) = Sandbox.debian_rootfs(; platform=get_host_target_spec(config).platform.host)

# For each directory that `Sandbox.scratch_persist_dir()` used, the one that builds keep
# their persist directories in instead: itself, or `tempdir()` if overlays don't work there
const persist_parents = Dict{String,String}()
const persist_parents_lock = ReentrantLock()

# A new persist directory for a build, for the caller to remove.  It goes where
# `Sandbox.scratch_persist_dir()` puts it (`SANDBOX_PERSISTENCE_DIR`, as on Yggdrasil's CI
# agents, or the depot), unless overlays can't keep their changes there, as on ZFS: then
# in `tempdir()`.  On macOS, it holds a disk image, which works on any filesystem.
function new_persist_dir()
    dir = Sandbox.scratch_persist_dir()
    Sys.islinux() || return dir
    preferred = dirname(dir)
    parent = try
        # The probe runs the native rootfs, which needs no interpreter registered
        @lock persist_parents_lock get!(persist_parents, preferred) do
            if Sandbox.probe_persist(preferred)
                preferred
            elseif Sandbox.probe_persist(tempdir())
                @warn("Overlays don't work in $(preferred), keeping the state of builds in $(tempdir()) instead")
                tempdir()
            else
                error("Overlays don't work in $(preferred) nor in $(tempdir()); set `SANDBOX_PERSISTENCE_DIR` to a directory on a filesystem that supports them (not ZFS or overlayfs)")
            end
        end
    catch
        rm(dir)
        rethrow()
    end
    parent == preferred && return dir
    rm(dir)
    return mktempdir(parent; cleanup=false)
end

"""
    SandboxConfig(config::BuildConfig, mounts; persist, env = config.env, verbose = false,
                  save_env = true, cwd = "/workspace/srcdir", kwargs...)

The sandbox that `config` builds in, with the `mounts` that `deploy(config)` returns.  Changes to
the rootfs and to the overlays go to the `persist` directory, which all runs of one build
(the build itself and its extractions) share.
"""
function SandboxConfig(config::BuildConfig,
                       mounts::Dict{String,Sandbox.Mount};
                       persist::Union{Nothing,String},
                       env = config.env,
                       verbose::Bool = false,
                       save_env::Bool = true,
                       cwd = "/workspace/srcdir",
                       @nospecialize(kwargs...))
    if !save_env
        env = copy(env)
        env["BB_SAVE_ENV"] = "false"
    end
    return SandboxConfig(;
        rootfs = build_rootfs(config),
        mounts,
        env,
        hostname = "bb8",
        persist,
        cwd,
        verbose,
        # TODO: Add targets here as well, for bootstrapping!
        multiarch = [get_host_target_spec(config).platform.host],
        kwargs...,
    )
end

# Pipes for the output of a sandbox, and the `OutputCollector` that sends what it writes to
# them to `log_io`, and to `stdout` if `verbose`.
function output_collector(log_io::IO; verbose::Bool = false)
    pipes = Dict("stdout" => PipeEndpoint(), "stderr" => PipeEndpoint())
    styles = Dict("stderr" => :red)
    outputs = IO[log_io]
    if verbose
        push!(outputs, stdout)
    end
    collector = OutputCollector(
        pipes,
        outputs,
        styles,
    )
    return pipes, collector
end

function runshell(config::BuildConfig; verbose::Bool = AbstractBuildMeta(config).verbose, shell::Cmd = `/bin/bash`)
    mounts, _ = deploy(config; verbose)
    persist = new_persist_dir()
    try
        run(SandboxConfig(config, mounts; persist, verbose), ignorestatus(shell))
    finally
        Sandbox.remove_persist(persist)
    end
end

# Run `cmd` in the sandbox `config` and return its status: `:success`, `:failed`, or
# `:errored` along with the exception if it couldn't be run.  An interrupt propagates, once
# the sandbox has stopped and its persist directory can be removed.
function run_trycatch(config::SandboxConfig, cmd::Cmd; stdout::IO, stderr::IO)
    local run_status
    run_exception = nothing
    run_backtrace = nothing
    process = nothing
    try
        Sandbox.register_multiarch(config)
        # `stdin` is closed while precompiling
        stdin = isopen(Base.stdin) ? Base.stdin : devnull
        process = run(pipeline(Sandbox.command(config, ignorestatus(cmd)); stdin, stdout, stderr); wait=false)
        if success(process)
            run_status = :success
        else
            run_status = :failed
        end
    catch e
        if process === nothing
            # Nothing will write to them, so end them for their readers
            close(stdout)
            close(stderr)
        elseif process_running(process)
            # The launcher passes SIGTERM on and waits for the sandbox to exit.  One that
            # ignores it, or another interrupt, gets it killed along with the launcher,
            # though the launcher can't wait for it then.
            kill(process)
            try
                timedwait(() -> process_exited(process), 10)
            finally
                process_exited(process) || kill(process, Base.SIGKILL)
                wait(process)
            end
        end
        isa(e, InterruptException) && rethrow()
        run_status = :errored
        run_exception = e
        run_backtrace = catch_backtrace()
    end
    return run_status, run_exception, run_backtrace
end

@trace_function args=(src_name=config.src_name, platform=target_platform_string(config)) function build!(config::BuildConfig;
                extract_arg_hints::Vector{<:Tuple} = Tuple[],
                disable_cache::Bool = !build_cache_enabled(AbstractBuildMeta(config)),
                debug_modes = AbstractBuildMeta(config).debug_modes,
                verbose::Bool = AbstractBuildMeta(config).verbose)
    meta = AbstractBuildMeta(config)
    meta.builds[config] = nothing

    # If we're asking for a dry run or our build_hash is not selected
    if should_skip(config, verbose)
        result = BuildResult_skipped(config)
        meta.builds[config] = result
        return result
    end

    # Hit our build cache and see if we've already done this exact build.
    if !disable_cache && !isempty(extract_arg_hints)
        try
            build_hash = spec_hash(config)
            if all(haskey(meta.build_cache, build_hash, extract_spec_hash(build_hash, args...)) for args in extract_arg_hints)
                trace_event(meta, "bb2.build_cache_hit"; args=(build_hash=string(build_hash),))
                if verbose
                    @info("Build cached", config, build_hash)
                else
                    @debug("Build cached", config, build_hash)
                end
                try
                    build_entry = meta.build_cache.build_entries[build_hash]
                    result = BuildResult_cached(config, build_entry)
                    meta.builds[config] = result
                    return result
                catch e
                    @error("Error while reading from build cache", exception=(e, catch_backtrace()))
                end
            else
                trace_event(meta, "bb2.build_cache_miss"; args=(build_hash=string(build_hash),))
                @debug("Build not cached", config)
                for extract_args in extract_arg_hints
                    @debug(" -> FAIL: ", build_hash, extract_hash=extract_spec_hash(build_hash, extract_args...))
                end
            end
        catch e
            @error("Unable to hit build cache", exception=(e, catch_backtrace()))
        end
    else
        @debug("Build cache disabled", disable_cache, isempty(extract_arg_hints))
    end

    # Declare these all as `local` so that we can inspect them in the `@infiltrate` below
    local run_status, run_exception, run_backtrace, build_log

    # Write build script out into a logfile
    build_log_io = IOBuffer()
    mounts, deployed = deploy(config; verbose)
    # The sources are on disk now, so record them for the JLL (and the build cache)
    srcs_records, dep_versions = with_trace(config, "bb2.source_records") do
        source_records(config), dependency_versions(config)
    end
    # Where the changes of the build go, for the extractions to see; the `BuildResult` owns it
    persist = new_persist_dir()
    local result
    try
        pipes, collector = output_collector(build_log_io; verbose)

        try
            if "build-start" ∈ debug_modes
                @warn("Launching debug shell")
                runshell(config; verbose)
            end

            with_trace(config, "bb2.build_script"; timer_name="build", args=(script="build_script.sh",)) do
                run_status, run_exception, run_backtrace = run_trycatch(
                    SandboxConfig(config, mounts; persist, verbose), `$(metadir_prefix())/build_script.sh`;
                    stdout=pipes["stdout"], stderr=pipes["stderr"],
                )
            end

            if run_status != :success && verbose
                @error("Build failed", run_status, exception=(run_exception, run_backtrace))
            end
            with_trace(config, "bb2.wait_build_collector") do
                wait(collector)
            end
        catch e
            run_status = :errored
            run_exception = e
            if verbose
                @error("Build failed (internal error)", run_status, exception=(run_exception, run_backtrace))
            end
        end

        build_log = String(take!(build_log_io))

        # Generate "log" artifact that will later be packaged up.
        log_artifact_hash = with_trace(config, "bb2.build_log_artifact") do; in_universe(meta.universe) do env
            Pkg.Artifacts.create_artifact() do artifact_dir
                open(joinpath(artifact_dir, "$(config.src_name)-build.log"); write=true) do io
                    write(io, build_log)
                end
            end
        end; end
        log_artifact_hash = SHA1Hash(log_artifact_hash)

        # Parse out the environment from the build
        if run_status != :errored
            env = with_trace(config, "bb2.parse_metadir_env") do
                parse_metadir_env(config, mounts, persist)
            end
        else
            env = Dict{String,String}()
        end

        # Try to capture the ccache statslog written to the metadir
        ccache_log_artifact_hash = nothing
        if run_status != :errored
            ccache_log_artifact_hash = with_trace(config, "bb2.ccache_log_artifact") do
                store_ccache_log_artifact(meta.universe, read_metadir_ccache_statslog(config, mounts, persist))
            end
        end

        result = BuildResult(
            config,
            run_status,
            run_exception,
            persist,
            mounts,
            deployed[metadir_prefix()],
            log_artifact_hash,
            env,
            ccache_log_artifact_hash,
            srcs_records,
            dep_versions,
        )
    catch
        # Not owned by a `BuildResult` yet, and the sandbox has stopped
        Sandbox.remove_persist(persist)
        rethrow()
    end
    meta.builds[config] = result

    if "build-stop" ∈ debug_modes || ("build-error" ∈ debug_modes && run_status != :success)
        @warn("""
        Dropping into Julia REPL, variables of interest include: `meta::BuildMeta`, `config::BuildConfig` and `result::BuildResult`
        Use `runshell(result; verbose)` to enter debug shell within extraction environment.
        """)
        if !verbose
            for line in split(build_log, "\n")[end-50:end]
                printstyled(line; color=:red)
                println()
            end
        end

        # Drop into REPL
        @infiltrate
    end
    return result
end
