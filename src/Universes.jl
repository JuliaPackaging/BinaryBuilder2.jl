using Pkg.Registry: RegistrySpec, RegistryInstance, PkgEntry, registry_info, uuids_from_name
using Artifacts
using JLLGenerator
using Random, TOML
using BinaryBuilderGitUtils
using KeywordArgumentExtraction
import LazyJLLWrappers
import LocalRegistry
import Git
import TreeArchival
using BinaryBuilderSources: atomic_write
using Scratch, Pkg, Dates
using gh_cli_jll
import Sandbox: cleanup
using Logging, LoggingExtras

export Universe, in_universe

const allow_github_authentication::Ref{Bool} = Ref(true)

# The `(depot, registry name)` pairs we have already downloaded during this session.
const downloaded_registries = Set{Tuple{String,String}}()

"""
    registries_to_download(registries, depot_path)

Return the subset of `registries` that we still need to fetch into `depot_path`: those
we have not already downloaded during this session, plus any that have since gone
missing from the depot.
"""
function registries_to_download(registries::Vector{RegistrySpec}, depot_path::String)
    return filter(registries) do reg
        return (depot_path, reg.name) ∉ downloaded_registries ||
               !ispath(registry_path(depot_path, reg.name))
    end
end

"""
    installed_registry_tree_hash(reg::RegistryInstance)

Return the git tree hash of the installed registry `reg` (for a git checkout, that of
`HEAD`), or `nothing` if it is neither a tarball nor a git checkout.
"""
function installed_registry_tree_hash(reg::RegistryInstance)
    if reg.tree_info !== nothing
        return bytes2hex(reg.tree_info.bytes)
    end
    if !isdir(joinpath(reg.path, ".git"))
        return nothing
    end
    return readchomp(Git.git(["-C", reg.path, "rev-parse", "HEAD^{tree}"]))
end

"""
    link_installed_registry_snapshot!(reg::RegistrySpec, tree_hash::String, depot_path::String)

If a depot on `DEPOT_PATH` has the snapshot `tree_hash` of `reg` installed, symlink it
into `depot_path` and return `true`.
"""
function link_installed_registry_snapshot!(reg::RegistrySpec, tree_hash::String, depot_path::String)
    regdir = joinpath(depot_path, "registries")
    if ispath(joinpath(regdir, reg.name)) || ispath(joinpath(regdir, string(reg.name, ".toml")))
        return false
    end
    depots = filter(d -> abspath(d) != abspath(depot_path), Base.DEPOT_PATH)
    for inst in Pkg.Registry.reachable_registries(; depots)
        same_registry = reg.uuid === nothing ? inst.name == reg.name : inst.uuid == reg.uuid
        if !same_registry || installed_registry_tree_hash(inst) != tree_hash
            continue
        end
        mkpath(regdir)
        if isdir(inst.path)
            symlink(inst.path, joinpath(regdir, reg.name))
        else
            # `inst.path` is the `.toml` that names the tarball next to it
            tarball = TOML.parsefile(inst.path)["path"]::String
            symlink(joinpath(dirname(inst.path), tarball), joinpath(regdir, tarball))
            symlink(inst.path, joinpath(regdir, string(reg.name, ".toml")))
        end
        return true
    end
    return false
end

"""
    download_registry_snapshot!(reg::RegistrySpec, tree_hash::String, depot_path::String)

Make the snapshot of `reg` whose git tree hash is `tree_hash` available in `depot_path`,
linking an installed copy if a depot on `DEPOT_PATH` has one, and otherwise downloading
it from the package server the same way that `Pkg` stores the registries it downloads
(a tarball next to a `.toml` that records its tree hash).  Does nothing if `depot_path`
already holds that snapshot.
"""
function download_registry_snapshot!(reg::RegistrySpec, tree_hash::String, depot_path::String;
                                     verbose::Bool = false)
    regdir = joinpath(depot_path, "registries")
    toml_path = joinpath(regdir, string(reg.name, ".toml"))
    if isfile(toml_path) && get(TOML.parsefile(toml_path), "git-tree-sha1", nothing) == tree_hash
        return
    end
    if link_installed_registry_snapshot!(reg, tree_hash, depot_path)
        return
    end

    server = Pkg.pkg_server()
    if server === nothing || reg.uuid === nothing
        throw(ArgumentError("Cannot download snapshot $(tree_hash) of registry '$(reg.name)' without a package server"))
    end
    url = "$(server)/registry/$(reg.uuid)/$(tree_hash)"
    mkpath(regdir)
    tarball_name = string(reg.name, ".tar.gz")
    atomic_write(joinpath(regdir, tarball_name)) do tmp_tarball
        try
            Pkg.PlatformEngines.download_verify(url, nothing, tmp_tarball; quiet_download=!verbose)
        catch e
            throw(ArgumentError("Unable to download snapshot $(tree_hash) of registry '$(reg.name)' from $(url): $(sprint(showerror, e))"))
        end
        if !Pkg.PlatformEngines.verify_archive_tree_hash(tmp_tarball, Base.SHA1(tree_hash))
            throw(ArgumentError("Snapshot of registry '$(reg.name)' downloaded from $(url) does not match its tree hash"))
        end

        # Get rid of any unpacked copy of this registry, so that it can't shadow our snapshot.
        rm(joinpath(regdir, reg.name); force=true, recursive=true)
    end
    atomic_write(toml_path) do tmp_toml
        open(tmp_toml; write=true) do io
            TOML.print(io, Dict(
                "uuid" => string(reg.uuid),
                "git-tree-sha1" => tree_hash,
                "path" => tarball_name,
            ))
        end
    end
end

function update_registries!(registries::Vector{RegistrySpec},
                            depot_path::String;
                            registry_hashes::Dict{String,String} = Dict{String,String}(),
                            verbose::Bool = false)
    # For each registry, update it and then check it out into the given `depot_path`
    # if it does not already exist there.
    mkpath(joinpath(depot_path, "registries"))
    registry_update_toml_path = joinpath(depot_path, "scratchspaces", string(Scratch.find_uuid(Pkg)), "registry_updates.toml")
    if !isfile(registry_update_toml_path)
        registry_update_log = Dict{String, Any}()
    else
        registry_update_log = TOML.parsefile(registry_update_toml_path)
    end

    # Always start a session from an up-to-date registry, but download it only once:
    # `Universe()` is constructed once per `build_tarballs.jl` invocation, and picking up
    # a new `General` commit partway through a session would change the registry out from
    # underneath a build that is already in flight.  Note that landing on a newer registry
    # is no longer a threat to our caches either way: `spec_hash(::JLLSource)` hashes only
    # the slice of the registries that the JLL in question resolves against, so unrelated
    # `General` commits don't invalidate anything.
    #
    # Registries named in `registry_hashes` are instead pinned to that exact snapshot, so
    # that separate sessions (e.g. the jobs of a CI pipeline) all hash and resolve against
    # the same registries.  The slice of `General` that `spec_hash(::JLLSource)` covers is
    # small, but not empty: a session that picked up a new version of something within it
    # would compute different build hashes than one that didn't.
    unknown_pins = setdiff(keys(registry_hashes), [reg.name for reg in registries])
    if !isempty(unknown_pins)
        throw(ArgumentError("Registry hashes given for unknown registries: $(join(unknown_pins, ", "))"))
    end
    for reg in registries
        if haskey(registry_hashes, reg.name)
            download_registry_snapshot!(reg, registry_hashes[reg.name], depot_path; verbose)
        end
    end

    to_download = registries_to_download(filter(reg -> !haskey(registry_hashes, reg.name), registries), depot_path)
    if !isempty(to_download)
        # `download_registries()` only fetches the registries that the depot is missing,
        # so update the ones it already holds.  Pkg keeps its registry update log in
        # `DEPOT_PATH[1]`, so point that at `depot_path`, where our own entries (written
        # below) lie in the future and must not hold the update back.
        to_update = filter(reg -> ispath(registry_path(depot_path, reg.name)), to_download)
        if !isempty(to_update)
            pushfirst!(DEPOT_PATH, depot_path)
            try
                Pkg.Registry.update(to_update; io=verbose ? stdout : devnull, depots=[depot_path],
                                    update_cooldown=Millisecond(typemin(Int64)))
            finally
                popfirst!(DEPOT_PATH)
            end
        end
        Pkg.Registry.download_registries(verbose ? stdout : devnull, to_download, depot_path)
        for reg in to_download
            push!(downloaded_registries, (depot_path, reg.name))
        end
    end
    
    for reg in registries
        # We arbitrarily add a month onto here, making the (hopefully well-founded) assertion
        # that we will never have a build that takes more than a month.
        registry_update_log[string(reg.uuid)] = now() + Month(1)
    end
    # Also don't ever try to update our local registry
    registry_update_log[string(_BB2_LOCAL_REGISTRY_UUID)] = now() + Month(1)

    # Tell Pkg not to try to update any of these registries, ever.  We'll always be the one to do so.
    mkpath(dirname(registry_update_toml_path))
    open(registry_update_toml_path; write=true) do io
        TOML.print(io, registry_update_log)
    end

    # Finally, load each registry into a `RegistryInstance` for future use:
    return [RegistryInstance(registry_path(depot_path, reg.name)) for reg in registries]
end

const _BB2_LOCAL_REGISTRY_UUID = Base.UUID("79727473-6967-6552-6c61-636f4c324242")
function create_local_registry(depot_path::String)
    local_reg_spec = Pkg.Registry.RegistrySpec(;
            name = "BB2LocalRegistry",
            uuid = _BB2_LOCAL_REGISTRY_UUID,
            path = joinpath(depot_path, "registries", "BB2LocalRegistry") ,
        )
    if !isdir(local_reg_spec.path)
        with_logger(NullLogger()) do
            LocalRegistry.create_registry(local_reg_spec.path, local_reg_spec.path; push=false)
        end
    end
    return local_reg_spec
end

"""
    Universe

A Universe creates an ephemeral depot with a set of registries, a default
environment, and dev'ed packages representing packages built by BinaryBuilder.
The Universe configuration also controls how and where built packages are
deployed, e.g. to which registry and which 
"""
struct Universe
    name::Union{Nothing,String}
    depot_path::String
    registries::Vector{RegistrySpec}
    registry_instances::Vector{RegistryInstance}

    # Registry snapshots (by name) that we are pinned to; see `update_registries!()`.
    registry_hashes::Dict{String,String}
    persistent::Bool

    # `deploy_org` here refers to a Github organization/user to deploy to.
    # If this is specified, `Foo_jll` will be deployed to `https://github.com/$(deploy_org)/Foo_jll.jl`
    # and, unless `register_url` is given, the registry changes will be pushed to
    # `https://github.com/$(deploy_org)/General`
    deploy_org::Union{Nothing,String}

    # If this is specified, the registry changes are pushed as a branch directly to this
    # registry (e.g. `https://github.com/JuliaRegistries/General`) and a pull request is
    # opened against it.  It must be the URL of one of `registries` (or of a fork of it,
    # such as `https://github.com/$(deploy_org)/General`), which is then the one we
    # register into.  On Yggdrasil, we run with `deploy_org = "JuliaBinaryWrappers"` but
    # `register_url = "https://github.com/JuliaRegistries/General"`.
    register_url::Union{Nothing,String}

    function Universe(name::Union{Nothing,AbstractString} = nothing;
                      depot_path::Union{Nothing,AbstractString} = nothing,
                      deploy_org::Union{Nothing,AbstractString} = nothing,
                      registries::Vector{RegistrySpec} = copy(Pkg.Registry.DEFAULT_REGISTRIES),
                      register_url::Union{Nothing,AbstractString} = nothing,
                      registry_hashes::AbstractDict{<:AbstractString,<:AbstractString} = Dict{String,String}(),
                      persistent::Bool = false,
                      kwargs...)
        @ensure_all_kwargs_consumed_header()
        if isempty(registries)
            throw(ArgumentError("Must pass at least one registry to `Universe()`!"))
        end
        if register_url !== nothing
            if deploy_org === nothing
                throw(ArgumentError("Cannot register with a local deployment!"))
            end
            if find_registry(registries, register_url) === nothing
                throw(ArgumentError("Cannot register into '$(register_url)', as it is not (a fork of) one of the universe's registries: $(join([reg.url for reg in registries], ", "))"))
            end
        end

        # If `depot_path` is not given, default to the `universes_dir()`.
        if depot_path === nothing
            # The directory name is either the given name, or a timestamped-random string
            universe_dir_name = something(
                name,
                string(Dates.format(now(), "yyyy-mm-dd-HH-MM-SS"), "-", randstring(4)),
            )
            depot_path = universes_dir(universe_dir_name)
        end
        depot_path = abspath(depot_path)

        # We always attempt to share the `artifacts` and `packages` directories of our universe with the `jllsource_depot`.
        BinaryBuilderSources.make_thin_depot!(depot_path)

        # Ensure the upstream registries are up to date (or at the snapshots we're pinned to)
        registry_hashes = Dict{String,String}(string(k) => string(v) for (k, v) in registry_hashes)
        registry_instances = update_registries!(registries, depot_path; registry_hashes)

        # Create our own, empty registry we'll register things into.
        local_reg_spec = create_local_registry(depot_path)
        insert!(registries, 1, local_reg_spec)
        insert!(registry_instances, 1, RegistryInstance(local_reg_spec.path))

        if deploy_org !== nothing
            # Authenticate to GitHub, then ensure that we are either deploying to our
            # user, or an organization we are a part of
            if allow_github_authentication[]
                with_gh_token(ensure_gh_authenticated, deploy_org)
                obstacle = gh_deploy_obstacle(deploy_org)
                if obstacle !== nothing
                    throw(ArgumentError("cannot deploy to user/organization '$(deploy_org)':\n$(obstacle)"))
                end

                # The registry may be pushed directly to `register_url` rather than to a fork
                # in `deploy_org`, possibly with its own token from the `access_tokens` preference.
                # A registry within `deploy_org` may not exist yet, as we fork it on first use.
                reg_repo = register_url === nothing ? nothing : gh_repo_name(register_url)
                if reg_repo !== nothing && lowercase(first(split(reg_repo, "/"))) != lowercase(deploy_org)
                    with_gh_token(ensure_gh_authenticated, reg_repo)
                    obstacle = gh_push_obstacle(reg_repo)
                    if obstacle !== nothing
                        throw(ArgumentError("cannot push to registry '$(reg_repo)':\n$(obstacle)"))
                    end
                end
            end
        end

        # Ensure that this universe's environment uses our version of LazyJLLWrappers,
        # since we may be testing things or have some local patch.
        uni = new(
            name === nothing ? nothing : string(name),
            depot_path,
            registries,
            registry_instances,
            registry_hashes,
            persistent,
            deploy_org,
            register_url === nothing ? nothing : string(register_url),
        )
        prune!(uni)
        try
            dev_bb2_packages(uni)
        catch e
            @warn("Unable to dev BB2 packages in universe, perhaps you need to clean it out", uni.depot_path, e)
        end

        # If we are not persistent, clean this universe up at the end of our run
        if !persistent
            push!(get_exit_hooks(), uni)
        end

        @ensure_all_kwargs_consumed_check(kwargs)
        return uni
    end
end

function cleanup(uni::Universe; silent::Bool = false)
    if !uni.persistent && isdir(uni.depot_path)
        if !silent
            @info("Cleaning up universe", depot_path=uni.depot_path)
        end
        rm(uni.depot_path; force=true, recursive=true)
    end
end

"""
    registry_hashes(u::Universe)

Return the git tree hashes of the snapshots of the (upstream, tarball) registries in
`u`, keyed by registry name.  Passing these as `registry_hashes` to another `Universe`
(or as `--registry-hashes` to `build_tarballs.jl`) makes it resolve against the very
same registries, even if they have been updated in the meantime.
"""
function registry_hashes(u::Universe)
    return Dict{String,String}(
        reg.name => bytes2hex(reg.tree_info.bytes)
        for reg in u.registry_instances if reg.tree_info !== nothing
    )
end

function Base.show(io::IO, uni::Universe)
    println(io, "Universe$(uni.name === nothing ? "" : " $(uni.name)")")
    println(io, "  Registries:")
    for reg in uni.registries
        println(io, "   - $(reg.name) [$(reg.uuid)]")
    end
    println(io, "  Depot Path: $(uni.depot_path)")
    if uni.deploy_org !== nothing
        println(io, "  Deploy target: https://github.com/$(uni.deploy_org)")
    end
end

Artifacts.artifact_path(u::Universe, hash::Base.SHA1) = joinpath(u.depot_path, "artifacts", bytes2hex(hash.bytes))
Artifacts.artifact_path(u::Universe, hash::SHA1Hash) = artifact_path(u, Base.SHA1(hash))
Artifacts.artifact_path(hash::SHA1Hash) = artifact_path(Base.SHA1(hash))

raw"""
    in_universe(f::Function, u::Universe;
                extra_depots::Vector{String} = String[],
                append_bundled_depot_path::Bool = true)

Opens the dimensional portal, transporting execution of `f(env)` into the provided
universe, causing all `Pkg` operations to resolve with respect to that universe.
Also adds the default bundled depots and any extra depots desired by the user as
specified by `extra_depots` and `append_bundled_depot_path`.  This is most commonly
used to allow artifacts and packages to be loaded from a shared cache depot.

             .,-:;//;:=,
         . :H@@@MM@M#H/.,+%;,
      ,/X+ +M@@M@MM%=,-%HMMM@X/,
     -+@MM; $M@@MH+-,;XMMMM@MMMM@+-
    ;@M@@M- XM@X;. -+XXXXXHHH@M@M#@/.
  ,%MM@@MH ,@%=            .---=-=:=,.
  -@#@@@MX .,              -%HX$$%%%+;
 =-./@M@M$                  .;@MMMM@MM:
 X@/ -$MM/                    .+MM@@@M$
,@M@H: :@:                    . -X#@@@@-
,@@@MMX, .                    /H- ;@M@M=
.H@@@@M@+,                    %MM+..%#$.
 /MMMM@MMH/.                  XM@MH; -;
  /%+%$XHH@$=              , .H@@@@MX,
   .=--------.           -%H.,@@@@@MX,
   .%MM@@@HHHXX$$$%+- .:$MMX -M@@MM%.
     =XMMM@MM@MM#H;,-+HMM@M+ /MMMX=
       =%@M@M#@$-.=$@MM@@@M; %M%=
         ,:+$+-,/H#MMMMMMM@- -,
               =++%%%%+/:-.
"""
function in_universe(f::Function, u::Universe;
                     extra_depots::Vector{String} = String[],
                     append_bundled_depot_path::Bool = true)
    # Save old `DEPOT_PATH`
    old_depot_path = copy(Base.DEPOT_PATH)

    # force-set `DEPOT_PATH` to just our Universe's depot, with the stdlib depots included
    empty!(Base.DEPOT_PATH)
    append!(Base.DEPOT_PATH, [
        abspath(u.depot_path),
        extra_depots...,
    ])
    if append_bundled_depot_path
        # On Julia v1.11+, this is simple because of https://github.com/JuliaLang/julia/commit/9443c761871c4db9c3213a1e01804286292c3f4d
        if isdefined(Base, :append_bundled_depot_path!)
            Base.append_bundled_depot_path!(Base.DEPOT_PATH)
        else
            # On older Julias, we need to drop the default user depot.
            temp_DEPOT_PATH = String[]
            Base.append_default_depot_path!(temp_DEPOT_PATH)
            pop!(temp_DEPOT_PATH)
            append!(Base.DEPOT_PATH, temp_DEPOT_PATH)
        end
    end

    # Ensure that subprocesses use the correct depot path
    env = Dict("JULIA_DEPOT_PATH" => join(Base.DEPOT_PATH, ":"))

    try
        # Invoke the user function
        Pkg.activate(environment_path(u)) do
            f(env)
        end
    finally
        # No matter what happens, reset the DEPOT_PATH to what it should be.
        empty!(Base.DEPOT_PATH)
        append!(Base.DEPOT_PATH, old_depot_path)
    end
end

depot_path(u::Universe) = u.depot_path
function environment_path(u::Universe)
    env_path = joinpath(u.depot_path, "environments", "binarybuilder")
    mkpath(env_path)
    touch(joinpath(env_path, "Project.toml"))
end

function registry_path(depot_path::String, reg_name::String)
    toml_path = joinpath(depot_path, "registries", string(reg_name, ".toml"))
    if isfile(toml_path)
        return toml_path
    else
        return joinpath(depot_path, "registries", reg_name)
    end
end

function registry_path(u::Universe, registry::RegistrySpec)
    return registry_path(u.depot_path, registry.name)
end

# Pkg 1.13 takes the registry too (`registry_info(reg, entry)`); older Pkgs take the entry.
pkg_registry_info(reg::RegistryInstance, entry::PkgEntry) =
    applicable(registry_info, reg, entry) ? registry_info(reg, entry) : registry_info(entry)

# Calls `f` with the `PkgInfo` of `pkg_name` in each registry that has it.  This goes
# through Pkg's own parsed registry data rather than the registry's files: for a
# compressed registry, Pkg (1.13+) deletes a package's files from the instance's
# `in_memory_registry` once it has parsed them into the package's `PkgInfo`, and
# `RegistryInstance(path)` hands out the instance that Pkg itself uses (from its
# `REGISTRY_CACHE`), so after any Pkg operation that touched the package in this
# process (e.g. resolving a build's dependencies), its files are gone from there.
function registry_package_lookup(f::Function, u::Universe, pkg_name::String; registries = u.registry_instances)
    for reg_inst in registries
        pkg_uuids = uuids_from_name(reg_inst, pkg_name)
        if isempty(pkg_uuids)
            continue
        end

        # I don't think this should ever really have more than one, let's just
        # error if that happens so that we can think about what to actually do.
        pkg_uuid = only(pkg_uuids)
        f(pkg_registry_info(reg_inst, reg_inst.pkgs[pkg_uuid]))
    end
end

"""
    get_package_repo(uni::Universe, pkg_name::String)

Given a package name, return the repository url for that package by looking
through the set of registries within `uni`.  In the event that multiple
unique repository URLs are found for a single package, print a warning, but
arbitrarily choose the first as the true URL.
"""
function get_package_repo(uni::Universe, pkg_name::String; kwargs...)
    repos = String[]
    registry_package_lookup(uni, pkg_name; kwargs...) do info
        info.repo === nothing || push!(repos, info.repo)
    end
    repos = unique(repos)
    if length(repos) > 1
        @warn("Multiple package repositories found for '$(pkg_name)', arbitrarily using one!", repos)
    end
    if isempty(repos)
        return nothing
    end
    return first(repos)
end

"""
    get_package_versions(uni::Universe, pkg_name::String)

Given a package name, return the list of versions for that package by looking
through the set of registries within `uni`.  Combines the set of all versions
across all registries in `uni`.
"""
function get_package_versions(uni::Universe, pkg_name::String; kwargs...)
    versions = VersionNumber[]
    registry_package_lookup(uni, pkg_name; kwargs...) do info
        append!(versions, keys(info.version_info))
    end
    return versions
end

"""
    prune!(u::Universe)

Given a universe, look through its default 'binarybuilder' environment
and remove any deps that no longer exist.  This helps when previous builds
in a persistent universe have been canceled.
"""
function prune!(u::Universe)
    env_path = joinpath(u.depot_path, "environments", "binarybuilder", "Project.toml")
    if isfile(env_path)
        proj = try
            TOML.parsefile(env_path)
        catch
            nothing
        end
        if proj !== nothing && haskey(proj, "deps") && !isempty(proj["deps"])
            filter!(proj["deps"]) do (dep_name, _)
                # Special-case our insertion of LazyJLLWrappers from Universe()
                if dep_name == "LazyJLLWrappers"
                    return true
                end
                return isfile(joinpath(u.depot_path, "dev", dep_name, "JLL.toml"))
            end
            # Pkg errors if `[sources]` lists a package that is not in `[deps]`
            if haskey(proj, "sources")
                filter!(((dep_name, _),) -> haskey(proj["deps"], dep_name), proj["sources"])
            end
            open(env_path, write=true) do io
                TOML.print(io, proj)
            end
        end
    end
end

"""
    target_julia_version(u::Universe, jll_paths::String...)

Return the oldest Julia version that is supported by all JLLs in `u` and in `jll_paths`.
Never returns a version older than the running Julia.
"""
function target_julia_version(u::Universe, jll_paths::String...)
    # Skip JLLs whose files no longer exist, e.g. from a canceled build
    dev_paths = filter(isdir, [joinpath(u.depot_path, "dev", name) for name in registered_jlls(u)])
    julia_specs = map([dev_paths; jll_paths...]) do path
        project = TOML.parsefile(joinpath(path, "Project.toml"))
        return Pkg.Types.semver_spec(get(get(project, "compat", Dict()), "julia", "1"))
    end
    # Try the running Julia first, then the minimum version of each newer compat range
    lower_bounds = [VersionNumber(range.lower.t...) for spec in julia_specs for range in spec.ranges]
    candidates = [VERSION; sort(filter(>(VERSION), lower_bounds))]
    idx = findfirst(v -> all(spec -> v ∈ spec, julia_specs), candidates)
    if idx === nothing
        throw(ArgumentError("No Julia version >= $(VERSION) is supported by all JLLs in universe $(u.depot_path)"))
    end
    return candidates[idx]
end

function dev_bb2_packages(uni::Universe)
    julia_version = target_julia_version(uni)
    in_universe(uni) do env
        Pkg.resolve(;io=devnull, julia_version)
        # Add our version of LazyJLLWrappers, just in case someone wants to
        # load a JLL that they built locally, and they're depending on some
        # features that they've added to LazyJLLWrappers.
        Pkg.develop(;path=joinpath(Base.pkgdir(LazyJLLWrappers)), io=devnull, julia_version)
    end
end


function contains_jll(u::Universe, name::String)
    if !endswith(name, "_jll")
        name = "$(name)_jll"
    end
    in_universe(u) do env
        ctx = Pkg.Types.Context()
        pkg_entries = collect(values(filter(((uuid, pkg_entry),) -> pkg_entry.name == name && pkg_entry.path !== nothing, ctx.env.manifest.deps)))
        if isempty(pkg_entries)
            return false
        end
        pkg_entry = only(pkg_entries)
        return startswith(pkg_entry.path, u.depot_path)
    end
end

function registered_jlls(u::Universe)
    in_universe(u) do env
        ctx = Pkg.Types.Context()
        return map(pkg_entry -> pkg_entry.name,
            values(filter(ctx.env.manifest.deps) do (uuid, pkg_entry)
                return pkg_entry.path !== nothing &&
                       endswith(pkg_entry.name, "_jll") &&
                       startswith(pkg_entry.path, joinpath(u.depot_path, "dev"))
            end)
        )
    end
end

"""
    reset_timeline!(u::Universe)

Reset a universe back to its pristine state.  Removes all previous registrations
and clears the environment of the dev'ed JLLs.
"""
function reset_timeline!(u::Universe)
    # Update registries to the latest, but skip the first one since
    # it's our local registry and it errors out if we try to update it.
    u.registry_instances[2:end] .= update_registries!(u.registries[2:end], u.depot_path; u.registry_hashes)

    # Clear out our local registry and recreate it
    rm(joinpath(u.depot_path, "registries", "BB2LocalRegistry"); force=true, recursive=true)
    local_reg_spec = create_local_registry(u.depot_path)
    u.registry_instances[1] = RegistryInstance(local_reg_spec.path)

    # Clear environment
    rm(joinpath(u.depot_path, "environments", "binarybuilder"); force=true, recursive=true)

    # Re-dev any BB2 packages we need
    dev_bb2_packages(u)
end

"""
    exported_artifact_filename(build_name, auxiliary_name, version, platform; compressor = "gzip")

Given the parameters for an artifact within a JLL, generate its filename.  This
follows BinaryBuilder's `<name>.v<version>.<triplet>.tar.gz` naming, with the
full triplet of `platform` (including any OS version).  The main artifact of a
build is named after the build alone, while auxiliary artifacts append their
name to it:

    Readline.v1.0.0.x86_64-linux-gnu.tar.gz
    Readline-build_log.v1.0.0.x86_64-linux-gnu.tar.gz
    Readline.v1.0.0.aarch64-apple-darwin20.tar.zst
"""
function exported_artifact_filename(build_name::String,
                                    auxiliary_name::Union{Nothing,String},
                                    version::VersionNumber,
                                    platform::AbstractPlatform;
                                    compressor::String = "gzip")
    ret = build_name
    if auxiliary_name !== nothing
        ret = string(ret, "-", auxiliary_name)
    end
    ret = string(ret, ".v", version, ".", triplet(platform))

    if compressor == "gzip"
        ret = string(ret, ".tar.gz")
    elseif compressor == "zstd"
        ret = string(ret, ".tar.zst")
    else
        throw(ArgumentError("Unknown extension for compressor '$(compressor)'"))
    end
    return ret
end

function export_artifact!(artifact_path::String, tarball_path::String;
                          compressor::String = "gzip")
    # Archive the main artifact
    rm(tarball_path; force=true)
    try
        TreeArchival.archive(artifact_path, tarball_path, compressor)
    catch e
        @error("Unable to export artifact", artifact_path, tarball_path)
        rethrow(e)
    end

    return tarball_path
end

"""
    export_artifacts!(u::Universe, jll::JLLInfo, tag_name::String, output_dir::String)

Given the built artifacts referenced by `jll`, export them to compressed
archives in `output_dir`, and update the `JLLArtifactBinding` objects
within `jll` to point to the location they will eventually be uploaded
to.  This function does not do the actual uploading, it merely fills
out the directory and the `jll` object.
"""
function export_artifacts!(u::Universe, jll::JLLInfo, tag_name::String,
                           output_dir::String; compressor::String="gzip")
    function update_binding!(binding, filepath)
        if u.deploy_org !== nothing
            tarball_hash = open(io -> SHA256Hash(sha256(io)), filepath)
            filename = basename(filepath)
            push!(binding.download_sources, JLLArtifactSource(
                string("https://github.com/$(u.deploy_org)/$(jll.name)_jll.jl/releases/download/$(tag_name)/$(filename)"),
                tarball_hash,
            ))
        end
    end

    # Archive each artifact, multi-threaded
    @sync begin
        for build in jll.builds
            Threads.@spawn begin
                update_binding!(build.artifact,
                    export_artifact!(
                        artifact_path(u, build.artifact.treehash),
                        joinpath(output_dir,
                            exported_artifact_filename(
                                build.name,
                                nothing,
                                jll.version,
                                build.platform;
                                compressor
                            ),
                        );
                        compressor,
                    )
                )

                # Next, archive each auxilliary artifact as well
                for (aux_name, art) in build.auxilliary_artifacts
                    update_binding!(art,
                        export_artifact!(
                            artifact_path(u, art.treehash),
                            joinpath(output_dir,
                                exported_artifact_filename(
                                    build.name,
                                    aux_name,
                                    jll.version,
                                    build.platform;
                                    compressor
                                ),
                            );
                            compressor,
                        )
                    )
                end
            end
        end
    end
end

"""
    deploy_jll(jll_path::String, deploy_org::String, jll_name::String
               tag_name::String, binaries_dir::String)

Deploy a jll to its repo in the given `deploy_org`.  Create a release to hold
the binaries and upload the binaries alongside the code.
"""
function deploy_jll(jll_path::String,
                    deploy_org::Union{Nothing,String},
                    branch_name::Union{Nothing,String},
                    jll_name::String,
                    tag_name::String,
                    binaries_dir::String,
                    verbose::Bool)
    # Early-exit if we're not actually deploying this up somewhere
    if deploy_org === nothing
        return
    end

    # Push it up to the github remote
    if verbose
        repo_url = "https://github.com/$(deploy_org)/$(jll_name)_jll.jl"
        if branch_name !== nothing
            repo_url = "$(repo_url)/tree/$(branch_name)"
        end 
        @info("Pushing JLL code", repo_url, branch_name)
    end
    github_remote = "https://github.com/$(deploy_org)/$(jll_name)_jll.jl"
    remote_url!(jll_path, deploy_org, github_remote)
    # Push only the branch and the tag of this deployment.  `jll_path` is cloned from a
    # mirror of the remote repository, so it holds every tag that repository had when we
    # cloned it, and pushing all of them would race with anyone else deploying to it,
    # re-creating tags they have since deleted.
    refspecs = [
        "+HEAD:refs/heads/$(head_branch(jll_path))",
        "+refs/tags/$(tag_name):refs/tags/$(tag_name)",
    ]
    push_args = ["-C", jll_path, "push", "--atomic", (verbose ? String[] : ["--quiet"])...,
                 deploy_org, refspecs...]
    BinaryBuilderGitUtils.git_authed(run, github_remote, push_args)

    # Upload binaries to a github release attached to the tag we just pushed
    if verbose
        @info("Uploading artifacts to GitHub release",
            url="https://github.com/$(deploy_org)/$(jll_name)_jll.jl/releases/$(tag_name)",
        )
    end
    gh_create_release("$(deploy_org)/$(jll_name)_jll.jl", tag_name, readdir(binaries_dir; join=true))
end

# A bare clone of the remote JLL repository at `url`, in the download cache shared by
# all universes and processes.  Hold `with_download_lock()` on this path while fetching
# into it or checking out from it.
jll_repo_cache_path(url::String) = source_download_cache(string(basename(url), "-", bytes2hex(sha256(url))))

# Clone the JLL repository at `url` into the download cache at `repo_path`, or bring an
# existing clone up to date.  Branches deleted from the remote are pruned, so that we do
# not check out a branch (e.g. `bb2/<universe>` on a fork) that no longer exists.
function update_jll_repo_cache!(url::String, repo_path::String; verbose::Bool = false)
    if ispath(joinpath(repo_path, "HEAD"))
        quiet = verbose ? String[] : ["--quiet"]
        BinaryBuilderGitUtils.git_authed(run, url, ["-C", repo_path, "fetch", "--prune", "origin", quiet...])
    else
        clone!(url, repo_path; verbose)
    end
end

# The bare repository that stands in for the remote repository of a JLL when not deploying,
# holding the versions registered in the universe.  It belongs to the universe, so that
# universes do not share it.
jll_local_repo_path(u::Universe, jll_name::String) = joinpath(u.depot_path, "jll_repos", "$(jll_name)_jll")

"""
    init_jll_repo(u::Universe, jll_name::String, jll_path::String; branch_name = nothing, verbose = false)

Check out the JLL's repository to `jll_path`, from `branch_name` if the repository has
it, otherwise from its default branch.  Returns the URL of the repository.
"""
function init_jll_repo(u::Universe, jll_name::String, jll_path::String;
                       branch_name::Union{Nothing,String} = nothing, verbose::Bool = false)
    # There are four possible control flows here:
    #  - The remote JLL repository already exists and we are deploying
    #    -> Fork it on github, clone the fork and push back up to it
    #  - The remote JLL repository already exists and we are not deploying
    #    -> Use a local bare repo within the universe, started as a copy of the remote one
    #  - The remote JLL repository does not exist and we are deploying
    #    -> Create a new repo, clone it, and push back up to it
    #  - The remote JLL repository does not exist and we are not deploying
    #    -> Use a local bare repo within the universe
    # When not deploying, the versions registered in the universe are pushed to its local
    # repo (see `register_jll!()`), which is what the universe's registry points Pkg at.

    # Note that we search for the "upstream" repo URL here only in our non-BB2Local registry
    upstream_url = get_package_repo(u, "$(jll_name)_jll"; registries=u.registry_instances[2:end])
    local_repo = jll_local_repo_path(u, jll_name)

    # This is the case if this was previously registered within this
    # universe when it did not exist previously.
    if upstream_url == local_repo
        upstream_url = nothing
    end

    if u.deploy_org !== nothing
        fork_org_repo = "$(u.deploy_org)/$(jll_name)_jll.jl"
        repo_url = "https://github.com/$(fork_org_repo)"
        repo_path = jll_repo_cache_path(repo_url)
    else
        repo_url = local_repo
        repo_path = local_repo
    end

    # Other processes (e.g. one per platform, or other universes) may be registering
    # this JLL at the same time, so hold the lock until we have our own checkout.
    BinaryBuilderSources.with_download_lock(repo_path) do
        if u.deploy_org !== nothing
            if !gh_repo_exists(fork_org_repo)
                if upstream_url === nothing
                    @debug("Creating JLL fork", repo_url)
                    gh_create(fork_org_repo)
                else
                    @debug("Forking JLL", repo_url)
                    gh_fork(upstream_url, u.deploy_org)
                end
                sleep(1)
            end
            @debug("Cloning JLL fork", repo_url, repo_path)
            update_jll_repo_cache!(repo_url, repo_path; verbose)
        elseif upstream_url !== nothing && !ispath(joinpath(repo_path, "HEAD"))
            upstream_cache = jll_repo_cache_path(upstream_url)
            @debug("Copying existing JLL repo", upstream_url, repo_path)
            BinaryBuilderSources.with_download_lock(upstream_cache) do
                update_jll_repo_cache!(upstream_url, upstream_cache; verbose)
            end
            run(Git.git(["clone", "--bare", (verbose ? String[] : ["--quiet"])..., upstream_cache, repo_path]))
        elseif upstream_url === nothing
            @debug("Initializing JLL repo", repo_path)
            init!(repo_path; verbose)
        end

        if branch_name !== nothing && isbranch(repo_path, branch_name)
            src_branch = branch_name
        else
            src_branch = head_branch(repo_path)
        end
        checkout!(repo_path, jll_path, src_branch; verbose)
    end
    return repo_url
end

const fetched_registries = Set{Base.UUID}()
function get_registry_clone(uni::Universe, reg::RegistrySpec, branch_name::Union{Nothing,String};
                            cache_dir::String = source_download_cache("registry_clones"),
                            force::Bool = false)
    reg_checkout_path = joinpath(uni.depot_path, "deploy_registries", reg.name)
    if force
        rm(reg_checkout_path; recursive=true, force=true)
    end

    reg_clone_path = joinpath(cache_dir, reg.name)
    # Only hit the network if we haven't fetched this registry this session
    if force || reg.uuid ∉ fetched_registries
        BinaryBuilderSources.with_download_lock(reg_clone_path) do
            clone!(reg.url, reg_clone_path)
        end
        push!(fetched_registries, reg.uuid)
    end

    if !isdir(reg_checkout_path)
        # Check out the head commit to that path
        head_commit = only(log(reg_clone_path; limit=1))
        reg_branch_name = @something(branch_name, head_branch(reg_clone_path))
        checkout!(reg_clone_path, reg_checkout_path, head_commit)

        # Make sure we're on the right branch name
        branch!(reg_checkout_path, reg_branch_name)
    end

    return reg_checkout_path
end

# Find the registry within `registries` that lives at the GitHub repository `url`.
# If there is none, `url` may be a fork (e.g. `deploy_org/General`), so we fall
# back to finding the registry with the same name as the repository.
function find_registry(registries::Vector{RegistrySpec}, url::AbstractString)
    repo = lowercase(gh_repo_name(url))
    for reg in registries
        if reg.url === nothing
            continue
        end
        reg_repo = try
            gh_repo_name(reg.url)
        catch
            continue
        end
        if lowercase(reg_repo) == repo
            return reg
        end
    end

    repo_name = last(split(repo, "/"))
    for reg in registries
        if lowercase(reg.name) == repo_name
            return reg
        end
    end
    return nothing
end

"""
    target_registry(u::Universe)

Return the upstream registry that deployed JLLs get registered into; this is the
registry at `u.register_url` if given, otherwise the first upstream registry.
"""
function target_registry(u::Universe)
    upstream_registries = u.registries[2:end]
    if u.register_url !== nothing
        return find_registry(upstream_registries, u.register_url)
    end
    return first(upstream_registries)
end

function add_dot_git(url::String)
    if endswith(url, ".git")
        return url
    end
    return string(url, ".git")
end

# The branch that the registration pull request from `branch` of the registry checkout at
# `reg_path` builds upon: whichever other branch starting with `prefix` that we pushed to
# `remote` holds the parent of our commit, or `nothing` (the registry's default branch).
function registry_pr_base(reg_path::AbstractString, remote::AbstractString, prefix::AbstractString, branch::AbstractString)
    refs = readchomp(Git.git([
        "-C", reg_path, "for-each-ref", "--points-at", "HEAD^",
        "--format=%(refname)", "refs/remotes/$(remote)/$(prefix)*",
    ]))
    branches = sort([ref[length("refs/remotes/$(remote)/")+1:end] for ref in split(refs, "\n"; keepempty=false)])
    filter!(!=(branch), branches)
    return isempty(branches) ? nothing : first(branches)
end

"""
    register_jll!(u::Universe, jll::JLLInfo)

Given a `JLLInfo`, generate the JLL out into the `dev` folder of the given universe,
upload the JLL and its binaries to the universe's `deploy_org`, and push up the
registry changes as well.
"""
function register_jll!(u::Universe, jll::JLLInfo; skip_artifact_export::Bool = false, verbose::Bool = false, meta = nothing)
    # Clone/fork/init ourselves a git repo
    if verbose
        @info("Initializing JLL repository", name=jll.name)
    end
    jll_path = joinpath(u.depot_path, "dev", "$(jll.name)_jll")
    export_dir = joinpath(u.depot_path, "tarballs", string(jll.name, "-v", jll.version))
    rm(jll_path; force=true, recursive=true)
    rm(export_dir; force=true, recursive=true)
    mkpath(export_dir)

    uni_branch_name = u.name !== nothing ? "bb2/$(u.name)" : nothing

    jll_repo_url = with_trace(meta, "bb2.init_jll_repo") do
        init_jll_repo(u, jll.name, jll_path; branch_name=uni_branch_name, verbose)
    end
    if uni_branch_name !== nothing
        branch!(jll_path, uni_branch_name)
    end

    # First, we have to archive each artifact into a tarball
    # and update the JLLArtifactBinding with some download sources (if non-local deploy)
    if u.name !== nothing
        tag_name = "$(jll.name)-v$(jll.version)-$(u.name)"
    else
        tag_name = "$(jll.name)-v$(jll.version)"
    end
    if !skip_artifact_export
        if verbose
            @info("Compressing artifacts", num_artifacts=length(jll.builds))
        end
        with_trace(meta, "bb2.export_artifacts") do
            export_artifacts!(u, jll, tag_name, export_dir)
        end
    end

    # Next, generate the JLL in-place and commit it
    with_trace(meta, "bb2.generate_jll") do
        generate_jll(jll_path, jll)
        commit!(jll_path, "$(jll.name) v$(jll.version)")
        tag!(jll_path, tag_name; force=true)
        if jll_repo_url == jll_local_repo_path(u, jll.name)
            # The universe-local repository is what the registry points Pkg at: give it
            # the commit, with its tag, so that every registered version stays reachable.
            run(Git.git(["-C", jll_path, "push", "--force", (verbose ? String[] : ["--quiet"])..., "origin",
                         "HEAD:refs/heads/$(head_branch(jll_path))", "+refs/tags/$(tag_name):refs/tags/$(tag_name)"]))
        end
        deploy_jll(jll_path, u.deploy_org, uni_branch_name, jll.name, tag_name, export_dir, verbose)
    end

    julia_version = target_julia_version(u, jll_path)
    with_trace(meta, "bb2.pkg_develop_jll") do; in_universe(u) do env
        # Next, add that JLL to the universe's environment
        # Pkg refuses to develop a package that is in the running Julia's sysimage
        # (e.g. `CompilerSupportLibraries_jll`, `OpenBLAS_jll`) unless this check is
        # off.  The universe's environment is never loaded into this process, so the
        # sysimage's copy does not matter here.
        respect = Pkg.RESPECT_SYSIMAGE_VERSIONS[]
        Pkg.respect_sysimage_versions(false)
        try
            Pkg.develop(;path=jll_path, io=verbose ? stdout : devnull, julia_version)
        finally
            Pkg.respect_sysimage_versions(respect)
        end
    end; end

    # Finally, register it into the universe's local BB2 registry
    reg_path = registry_path(u, first(u.registries))

    # This `with_logger()` will quash the unconditional `@info()` that LocalRegistry spits out
    with_trace(meta, "bb2.local_registry_register") do; with_logger(MinLevelLogger(current_logger(), verbose ? Logging.Info : Logging.Error)) do
        LocalRegistry.register(
            jll_path;
            registry=reg_path,
            commit=true,
            push=false,
            # We add `.git` here to better match what is already in the General repository.
            # A universe-local repository is given as a `file://` URL, as Pkg does not
            # accept the path of a bare repository.
            repo=isdir(jll_repo_url) ? "file://$(jll_repo_url)" : add_dot_git(jll_repo_url),
            # When iterating, this is pretty useful.
            ignore_reregistration=true,
        )
    end; end

    # Reload our cached RegistryInstance
    with_trace(meta, "bb2.reload_registry_instance") do
        u.registry_instances[1] = RegistryInstance(reg_path)
    end

    # Push the registry branch up
    if u.deploy_org !== nothing
        # If we're deploying, we actually need to re-register into our target registry (usually `General`)
        # In order to do that, we also need to make a clone of General, so let's do that here:
        target_reg = target_registry(u)

        # A pull request needs a branch of its own, so if we have no universe name
        # to name the branch after, we name it after the (unique) universe depot instead.
        reg_branch_name = uni_branch_name
        if reg_branch_name === nothing && u.register_url !== nothing
            reg_branch_name = "bb2/$(basename(u.depot_path))"
        end
        target_reg_path = get_registry_clone(u, target_reg, reg_branch_name)

        with_logger(MinLevelLogger(current_logger(), verbose ? Logging.Info : Logging.Error)) do
            LocalRegistry.register(
                jll_path;
                registry=target_reg_path,
                commit=true,
                push=false,
                repo=add_dot_git(jll_repo_url),
                # When iterating, this is pretty useful.
                ignore_reregistration=true,
            )
        end

        # Push directly to the registry we're registering into (e.g. `JuliaRegistries/General`),
        # or, if we're not registering, to our fork of the registry within `deploy_org`.
        reg_repo = gh_repo_name(something(u.register_url, "$(u.deploy_org)/$(target_reg.name)"))
        if !gh_repo_exists(reg_repo)
            gh_fork(target_reg.url, String(first(split(reg_repo, "/"))))
        end
        remote_url!(target_reg_path, u.deploy_org, "https://github.com/$(reg_repo)")
        if u.register_url === nothing
            push!(target_reg_path, u.deploy_org; force=true)
        else
            # Each registration gets a branch (and pull request) of its own, holding its
            # commit on top of the previous registration's branch, so that registering
            # several versions yields a chain of pull requests, one per version.
            pkg_name = "$(jll.name)_jll"
            pr_branch = "$(head_branch(target_reg_path))-$(pkg_name)-v$(jll.version)"
            pr_base = registry_pr_base(target_reg_path, u.deploy_org, "$(head_branch(target_reg_path))-", pr_branch)
            BinaryBuilderGitUtils.git_authed(run, "https://github.com/$(reg_repo)",
                ["-C", target_reg_path, "push", "--force", "--quiet", u.deploy_org, "HEAD:refs/heads/$(pr_branch)"])

            # Earlier versions that this universe registered sit further down the chain, so
            # only the first version of a package that upstream lacks is a new package.
            upstream_versions = get_package_versions(u, pkg_name; registries=u.registry_instances[2:end])
            our_versions = get_package_versions(u, pkg_name; registries=u.registry_instances[1:1])
            is_new_package = isempty(upstream_versions) && all(==(jll.version), our_versions)
            pr_url = gh_open_pr(
                reg_repo,
                "$(first(split(reg_repo, "/"))):$(pr_branch)",
                "New $(is_new_package ? "package" : "version"): $(pkg_name) v$(jll.version)",
                """
                Autogenerated JLL package registration

                * Registering JLL package $(pkg_name).jl
                * Repository: $(jll_repo_url)
                * Version: v$(jll.version)
                * Commit: $(bytes2hex(only(log(jll_path; limit=1))))
                """;
                base=pr_base,
            )
            # Link the chain into a GitHub stack, so that GitHub can rebase the pull
            # requests above one that has been merged.
            if pr_base !== nothing
                reg_owner = first(split(reg_repo, "/"))
                base_pr = with_gh_token(reg_repo) do
                    gh_api_jq("/repos/$(reg_repo)/pulls?state=open&head=$(reg_owner):$(pr_base)", ".[0].number")
                end
                if base_pr isa GitHubError
                    @warn("Not stacking registry pull request: unable to look up the one for its base branch",
                          pr_url, pr_base, exception=base_pr)
                elseif isempty(base_pr)
                    @warn("Not stacking registry pull request: no open pull request for its base branch", pr_url, pr_base)
                else
                    gh_stack_prs(reg_repo, parse(Int, base_pr), parse(Int, basename(pr_url)))
                end
            end
            if verbose
                @info("Registry pull request", pr_url)
            end
        end
    end
end

import Pkg
function Pkg.instantiate(u::Universe; kwargs...)
    in_universe(u) do env
        Pkg.instantiate(; kwargs...)
    end
end
