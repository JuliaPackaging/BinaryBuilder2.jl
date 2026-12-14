using SHA, Pkg
using Pkg.Registry: RegistryInstance, PkgEntry, registry_info, uuids_from_name
using Pkg.Types: VersionSpec
using JLLPrefixes: PkgSpec
using Base: UUID

# Every registered package implicitly depends on `julia`, which is not itself a
# registered package, so we never try to walk into it.
const JULIA_UUID = UUID("1222c4b2-2114-5bfd-aeef-88e4692bbb3e")

# The packages that JLLs use for their wrapper code (`JLLWrappers` and `LazyJLLWrappers`).
# We only ever install a JLL's artifacts, never its wrapper code, so their entries (and
# everything only they reach) are left out of our slices; see `registry_slice_hash()`.
const JLL_WRAPPER_UUIDS = Set{UUID}([
    UUID("692b3bcd-3c85-4b1f-b108-f13ce0eb3210"),  # JLLWrappers
    UUID("21706172-204c-4d4f-5420-656854206f44"),  # LazyJLLWrappers
])

# Guards the memoization tables in this file.  Both of them are keyed (at least in
# part) on a registry fingerprint, so entries never go stale; they only pile up,
# which `trim!()` deals with.  Registries without a fingerprint are never memoized.
const registry_slice_lock = ReentrantLock()

# (registry fingerprint, package UUID, requested versions) -> hash of that package's registry entry
const registry_entry_hashes = Dict{Tuple{String,UUID,String},String}()

# (fingerprints of all registries, root package UUIDs, requested versions) -> slice hash
const registry_slice_hashes = Dict{Tuple{String,String,String},String}()

# Keep our memoization tables from growing without bound as registries get updated
# over the lifetime of a long-lived process; everything in them is cheap to recompute.
function trim!(cache::AbstractDict, max_length::Int)
    if length(cache) > max_length
        empty!(cache)
    end
    return cache
end

"""
    tarball_registries(registries)

Return the subset of `registries` that were downloaded as a tarball, and so carry the
git tree hash of their content (see [`registry_fingerprint`](@ref)).  A registry that
lives as a git checkout on-disk (such as a `Universe`'s local registry) carries no such
hash, so its entries can't be memoized, and it can't be hashed wholesale.
"""
function tarball_registries(registries::Vector{RegistryInstance})
    return filter(reg -> reg.tree_info !== nothing, registries)
end

"""
    registry_fingerprint(reg::RegistryInstance)

Return a string that uniquely identifies the content of a tarball registry, or
`nothing` for any other registry.
"""
function registry_fingerprint(reg::RegistryInstance)
    reg.tree_info === nothing && return nothing
    return string(reg.uuid, "@", bytes2hex(reg.tree_info.bytes))
end

# Pkg 1.13 takes the registry too (`registry_info(reg, entry)`); older Pkgs take the entry.
entry_info(reg::RegistryInstance, entry::PkgEntry) =
    applicable(registry_info, reg, entry) ? registry_info(reg, entry) : registry_info(entry)

"""
    requested_versions(pkg::PkgSpec)

Return the `VersionSpec` that restricts which registered versions of `pkg` can be
resolved, or `nothing` if any of them can.  Only a package resolved from its registry
entry has one: a package developed by path or added from a git repository resolves to
whatever that path or repository holds.
"""
function requested_versions(pkg::PkgSpec)
    if pkg.path !== nothing || pkg.repo.source !== nothing || pkg.repo.rev !== nothing
        return nothing
    end
    versions = pkg.version isa VersionSpec ? pkg.version : VersionSpec(pkg.version)
    return versions == VersionSpec() ? nothing : versions
end

"""
    matching_versions(info, versions)

Return the versions in the registry info `info` that lie within `versions`, or all of
them if `versions` is `nothing`.
"""
function matching_versions(info, versions::Union{Nothing,VersionSpec})
    all_versions = collect(keys(info.version_info))
    versions === nothing && return all_versions
    return filter(v -> v in versions, all_versions)
end

"""
    matching_ranges(table, versions)

Return the keys of `table` (a `deps`/`compat` table of registry info, keyed by
`VersionRange`) that apply to at least one of `versions`, in a stable order.
"""
function matching_ranges(table::AbstractDict, versions::Vector{VersionNumber})
    ranges = filter(vr -> any(v -> v in vr, versions), collect(keys(table)))
    return sort!(ranges; by=string)
end

"""
    registry_entry_hash(reg::RegistryInstance, entry::PkgEntry, versions = nothing)

Hash everything the resolver can learn about a single package from a single registry:
its available versions and their tree hashes, and the dependencies and compat bounds
of each of those versions.  This is deliberately insensitive to the formatting of the
underlying `.toml` files, and to every other package in the registry.  If `versions`
is given, only the registered versions within it (and the dependencies and compat
bounds that apply to them) take part, as no other version can be resolved.

Entries of tarball registries are memoized; those of any other registry are hashed
again on every call, as nothing tells us when they change.
"""
function registry_entry_hash(reg::RegistryInstance, entry::PkgEntry,
                             versions::Union{Nothing,VersionSpec} = nothing)
    fingerprint = registry_fingerprint(reg)
    key = (something(fingerprint, ""), entry.uuid, string(something(versions, "")))
    if fingerprint !== nothing
        cached = lock(() -> get(registry_entry_hashes, key, nothing), registry_slice_lock)
        cached !== nothing && return cached
    end

    info = entry_info(reg, entry)
    available = matching_versions(info, versions)
    io = IOBuffer()
    println(io, entry.uuid, " ", entry.name)
    println(io, "repo = ", something(info.repo, ""), ", subdir = ", something(info.subdir, ""))
    for v in sort!(available)
        vinfo = info.version_info[v]
        println(io, "  ", v, " = ", vinfo.git_tree_sha1, vinfo.yanked ? " (yanked)" : "")
    end
    # `deps`/`compat` are `Dict`s keyed by `VersionRange`.  Hash what applies to each
    # version rather than the ranges themselves: registering a new version can rewrite
    # those ranges (e.g. split `["1.0.1-1"]` into `["1.0.1"]` and `["1.0.2-1"]`)
    # without changing what any existing version depends on.
    for (name, table) in (("deps", info.deps), ("compat", info.compat),
                          ("weak_deps", info.weak_deps), ("weak_compat", info.weak_compat))
        for v in available
            lines = String[]
            for vr in matching_ranges(table, [v])
                entries = table[vr]
                if entries isa AbstractSet
                    # Pkg 1.13: the deps of a version range are a set of UUIDs.
                    append!(lines, string.(entries))
                else
                    append!(lines, ("$(dep_name) = $(dep)" for (dep_name, dep) in entries))
                end
            end
            for line in sort!(lines)
                println(io, "  ", name, "[", v, "] ", line)
            end
        end
    end

    entry_hash = bytes2hex(sha1(take!(io)))
    if fingerprint !== nothing
        lock(registry_slice_lock) do
            trim!(registry_entry_hashes, 100_000)[key] = entry_hash
        end
    end
    return entry_hash
end

"""
    registered_uuids(pkg::PkgSpec, registries)

Return the UUIDs within `registries` that `pkg` could resolve to.  We look those up by
name (rather than by UUID) because `pkg.uuid` is only filled out once `prepare()` has
run, and `spec_hash()` must not depend on whether that has happened yet.
"""
function registered_uuids(pkg::PkgSpec, registries::Vector{RegistryInstance})
    if pkg.name !== nothing
        uuids = UUID[]
        for reg in registries
            append!(uuids, uuids_from_name(reg, pkg.name))
        end
        if !isempty(uuids)
            return unique!(uuids)
        end
    end
    if pkg.uuid !== nothing && any(haskey(reg.pkgs, pkg.uuid) for reg in registries)
        return [pkg.uuid]
    end
    return UUID[]
end

"""
    registered_dep_uuids(uuids, registries)

Return the UUIDs of every dependency that any registered version of any of `uuids`
has in `registries`.
"""
function registered_dep_uuids(uuids::Vector{UUID}, registries::Vector{RegistryInstance})
    dep_uuids = Set{UUID}()
    for uuid in uuids, reg in registries
        entry = get(reg.pkgs, uuid, nothing)
        entry === nothing && continue
        for (_, deps) in entry_info(reg, entry).deps
            # Older Pkgs map names to UUIDs; Pkg 1.13 has a set of UUIDs.
            for dep_uuid in (deps isa AbstractSet ? deps : values(deps))
                dep_uuid != JULIA_UUID && push!(dep_uuids, dep_uuid)
            end
        end
    end
    return sort!(collect(dep_uuids))
end

"""
    slice_roots(pkg::PkgSpec, registries)

Return the UUIDs within `registries` that the resolution of `pkg` starts from, or
`nothing` if we can't tell.

A package that is developed by path doesn't resolve against its own registry entry
(if it even has one) but against the dependencies listed in its `Project.toml`, so
those are our roots (see [`project_dep_uuids`](@ref)).  Otherwise these are the UUIDs
that `pkg` could resolve to (see [`registered_uuids`](@ref)).

A package added from a git repository at a commit doesn't resolve against its own
registry entry either: the commit alone determines its content and its `Project.toml`.
We can't see that `Project.toml` without fetching the repository, so we take the
dependencies of every registered version of the package as a stand-in for it (see
[`registered_dep_uuids`](@ref)).  That way a new registered version of the package
leaves our slice alone, while a change to anything it can depend on still shows up.

A package added from a git repository needn't be registered at all, and in that case
we can't find its dependencies, so we leave the registries out of it entirely rather
than hash them wholesale.  A package that tracks a branch (see [`tracks_branch`](@ref))
keeps its own registry entry as a root, if it has one.
"""
function slice_roots(pkg::PkgSpec, registries::Vector{RegistryInstance})
    if pkg.path !== nothing
        return project_dep_uuids(pkg)
    end
    uuids = registered_uuids(pkg, registries)
    if pkg.repo.source !== nothing && !tracks_branch(pkg)
        return registered_dep_uuids(uuids, registries)
    end
    if !isempty(uuids)
        return uuids
    end
    if pkg.repo.source !== nothing
        return UUID[]
    end
    return nothing
end

"""
    full_registries_hash(registries)

Hash the entirety of every tarball registry, such that any change to any of them
shows up.  This is our conservative fallback for packages we can't slice; see
[`registry_slice_hash`](@ref).  Other registries have no fingerprint to hash, so they
are left out.
"""
function full_registries_hash(registries::Vector{RegistryInstance})
    fingerprints = (registry_fingerprint(reg) for reg in tarball_registries(registries))
    return bytes2hex(sha1(string(fingerprints...)))
end

"""
    registry_slice_hash(pkg::PkgSpec, registries)

Hash only the pieces of `registries` that can change how `pkg` resolves: the registry
entries of `pkg` itself (or of its dependencies, for a package developed by path or
added from a git repository at a commit; see [`slice_roots`](@ref)) and, transitively,
of everything they can depend on.  This is what lets our JLL resolution caches (and everything keyed off
of them, such as `spec_hash(::JLLSource)`) survive a registry update that didn't touch
any package we care about.  `General` picks up new commits every few minutes, so
hashing the whole registry meant throwing away those caches on essentially every build.

We walk dependencies of *every* version of *every* package we reach, not just the
versions that happen to resolve today, because a new version of any of them is exactly
the kind of registry change that should invalidate the cache.  The one exception is
`pkg` itself, when it is resolved from its registry entry and requests particular
versions (see [`requested_versions`](@ref)): only those versions of it can resolve, so
we hash only them and walk only their dependencies, and leave out a registry that has
none of them.  We do not walk weak dependencies, as they can never pull a package into a
resolution; their compat bounds are still part of each entry's hash (see [`registry_entry_hash`](@ref)).  Walking them
too would reach most of `General` (e.g. `LazyJLLWrappers` reaches `JET` through a
chain of package extensions), at which point every `General` commit would invalidate
everything.  Without them, these closures are small: a leaf JLL reaches a handful of
packages, and a heavy one like `Qt6Base_jll` reaches a few dozen.

We don't walk into the JLL wrapper packages either (see `JLL_WRAPPER_UUIDS`).  Nearly
every JLL depends on one of them, but what we install is only ever a JLL's artifacts,
which its own version determines, so a new wrapper release changes nothing we install.
The compat bounds that JLLs place on them are still part of each JLL's entry hash.

Registries that live as git checkouts (such as a `Universe`'s local registry) take part
in the walk like any other, so that a package registered there (or a new version of
one) changes the slices that reach it, and nothing else.  As they have no fingerprint,
a slice that includes one is computed afresh on every call (see
[`registry_fingerprint`](@ref)).  If we can't find any roots for `pkg` (it isn't
registered in any registry, and doesn't come from a path or a git repository) we can't
compute a closure, so we fall back to hashing the tarball registries in their entirety.
"""
function registry_slice_hash(pkg::PkgSpec, registries::Vector{RegistryInstance})
    roots = slice_roots(pkg, registries)
    if roots === nothing
        return full_registries_hash(registries)
    end

    # The requested versions of `pkg` only restrict its own entry, so they only apply
    # when that entry is what we start from.
    versions = requested_versions(pkg)
    fingerprints = registry_fingerprint.(registries)
    memoize = all(!isnothing, fingerprints)
    cache_key = (join(something.(fingerprints, "")), join(sort(string.(roots)), ","), string(something(versions, "")))
    if memoize
        cached = lock(() -> get(registry_slice_hashes, cache_key, nothing), registry_slice_lock)
        cached !== nothing && return cached
    end

    # Breadth-first walk over the dependency graph as the registries describe it,
    # collecting a hash of each `(registry, package)` pair we touch along the way.
    entry_hashes = Tuple{String,String}[]
    seen = union(Set{UUID}(roots), JLL_WRAPPER_UUIDS)
    frontier = filter(uuid -> uuid ∉ JLL_WRAPPER_UUIDS, roots)
    while !isempty(frontier)
        uuid = pop!(frontier)
        for reg in registries
            entry = get(reg.pkgs, uuid, nothing)
            entry === nothing && continue
            entry_versions = (versions !== nothing && uuid in roots) ? versions : nothing
            info = entry_info(reg, entry)
            available = matching_versions(info, entry_versions)
            # A registry that has none of the requested versions (such as a `Universe`'s
            # local registry that holds another version of `pkg`) has no say in what `pkg`
            # resolves to.
            isempty(available) && continue
            push!(entry_hashes, (string(reg.uuid, "/", uuid), registry_entry_hash(reg, entry, entry_versions)))

            for vr in matching_ranges(info.deps, available)
                deps = info.deps[vr]
                # Older Pkgs map names to UUIDs; Pkg 1.13 has a set of UUIDs.
                for dep_uuid in (deps isa AbstractSet ? deps : values(deps))
                    if dep_uuid != JULIA_UUID && dep_uuid ∉ seen
                        push!(seen, dep_uuid)
                        push!(frontier, dep_uuid)
                    end
                end
            end
        end
    end

    # The walk order depends on `Dict` iteration order, so sort before hashing.
    sort!(entry_hashes)
    slice_hash = bytes2hex(sha1(string(("$(k) = $(v)\n" for (k, v) in entry_hashes)...)))
    if memoize
        lock(registry_slice_lock) do
            trim!(registry_slice_hashes, 10_000)[cache_key] = slice_hash
        end
    end
    return slice_hash
end
