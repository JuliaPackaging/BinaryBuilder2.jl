using BinaryBuilderProducts, JLLGenerator, MultiHashParsing
using Pkg.Types: semver_spec

export PackageConfig, package!

"""
    PackageConfig

Inputs needed to determine how a set of extractions are packaged.  Multiple extractions
can be packaged together into the same JLL, for instance you can create a "library-only"
variant of a JLL, and a variant with all headers and documentation included as well.
"""
struct PackageConfig
    # The name of the generated JLL; if not specified, defaults to `$(src_name)`. (no `_jll` at the end!)
    name::String

    # The JLL version this package will be published under
    version::VersionNumber

    # A mapping of name to list of extractions.  Most builds only have a
    # single entry in this dictionary, but advanced builds may have a default variant,
    # a debug variant, etc...
    named_extractions::Dict{String,Vector{ExtractResult}}

    # Extra JLL dependencies that are not implicit in the `ExtractResult`.
    # Often used for inter-build dependencies in complicated builds.
    extra_deps::Vector{PackageSpec}

    # Julia compat specification for this JLL
    julia_compat::String

    # Julia code defining `augment_platform!(p::Platform)`, which adds tags to the host
    # platform before the JLL's artifact is selected (both at load time and when Pkg
    # installs the JLL's artifacts).  Empty if the host platform is used as-is.
    augment_platform_block::String

    # Code spliced into the JLL's `__init__()` for every build of this JLL, or `nothing`.
    # It runs after the JLL's `artifact_dir` and product paths are set, so it may refer to them.
    init_block::Union{Nothing,String}

    # Our spec hash (see `spec_hash(::PackageConfig)`)
    spec_hash::SHA1Hash

    function PackageConfig(extractions::Dict{String,Vector{ExtractResult}};
                           jll_name::AbstractString = default_jll_name(extractions),
                           version_series::VersionNumber = default_jll_version_series(extractions),
                           extra_deps::Vector{PackageSpec} = PackageSpec[],
                           julia_compat::AbstractString = DEFAULT_JULIA_COMPAT,
                           augment_platform_block::AbstractString = "",
                           init_block::Union{Nothing,AbstractString} = nothing,
                           duplicate_extraction_handling::Symbol = :error)
        if isempty(extractions)
            throw(ArgumentError("extractions must not be empty!"))
        end

        # Ensure that each extraction comes from the same BuildMeta
        first_extract = first(first(values(extractions)))
        if any(any(e.config.build.config.meta != first_extract.config.build.config.meta for e in es) for (n,es) in extractions)
            throw(ArgumentError("Cannot package extractions from different BuildMeta objects!"))
        end

        if !Base.isidentifier(jll_name)
            throw(ArgumentError("Package name '$(jll_name)' is not a valid identifier!"))
        end

        for (name, extract_results) in extractions
            for er in extract_results
                if er.config.jll_name != jll_name
                    throw(ArgumentError("Extraction '$(name)' was extracted for JLL '$(er.config.jll_name)', but is being packaged as '$(jll_name)'!"))
                end
            end
        end

        if jll_name ∉ keys(extractions)
            throw(ArgumentError("One of the extractions must have the same name as the JLL itself!"))
        end

        # Pkg runs the generated `.pkg/select_artifacts.jl` only from Julia v1.7 on, so on
        # older Julia it would install artifacts for the un-augmented host platform.
        if !isempty(augment_platform_block) && !isempty(intersect(semver_spec(julia_compat), semver_spec("1.0 - 1.6")))
            throw(ArgumentError("`augment_platform_block` requires a `julia_compat` that admits only Julia v1.7 and later, got \"$(julia_compat)\""))
        end

        valid_deh_values = (:error, :ignore_all, :ignore_identical)
        if duplicate_extraction_handling ∉ valid_deh_values
            throw(ArgumentError("Invalid `duplicate_extraction_handling` value, must be one of: $(valid_deh_values)"))
        end

        # Check to make sure we don't have "duplicate extractions" listed here.  Of the
        # extractions for a platform, the one with the lowest `spec_hash` is kept, so the
        # choice doesn't depend on which builds were skipped.
        for (name, extract_results) in extractions
            duplicate_extractions = ExtractResult[]
            unique_extractions = Dict{AbstractPlatform,ExtractResult}()
            for extract_result in sort(extract_results; by = er -> string(spec_hash(er.config)))
                # If this extract result's platform is already in `unique_extractions`,
                # we push it onto `duplicate_extractions` according to our handling behavior
                if extract_result.config.platform ∈ keys(unique_extractions)
                    if duplicate_extraction_handling == :ignore_all
                        # If ignoring, do nothing
                    elseif duplicate_extraction_handling == :ignore_identical
                        # If ignoring identical, only push if not identical; an extraction
                        # that was skipped has no artifact to compare.
                        kept_artifact = unique_extractions[extract_result.config.platform].artifact
                        if kept_artifact !== nothing && extract_result.artifact !== nothing && kept_artifact != extract_result.artifact
                            push!(duplicate_extractions, extract_result)
                        end
                    else
                        # Otherwise always push
                        push!(duplicate_extractions, extract_result)
                    end
                else
                    unique_extractions[extract_result.config.platform] = extract_result
                end
            end
            filter!(r -> r ∈ values(unique_extractions), extract_results)

            if !isempty(duplicate_extractions)
                @error("Duplicate extractions found!  Maybe set `duplicate_extraction_handling` keyword argument?", name, duplicate_extractions)
                throw(ArgumentError("Duplicate extractions"))
            end
        end

        init_block = normalize_init_block(init_block)

        # Calculate the next version number immediately
        meta = AbstractBuildMeta(extractions)
        version = next_jll_version(meta.universe, "$(jll_name)_jll", version_series)

        julia_compat = string(julia_compat)
        augment_platform_block = string(augment_platform_block)
        hash = package_spec_hash(jll_name, extractions, extra_deps, julia_compat, augment_platform_block, init_block)
        return new(jll_name, version, extractions, extra_deps, julia_compat, augment_platform_block, init_block, hash)
    end
end

# An empty `init_block` (`BinaryBuilder`'s default) means there is no init code.
# Anything else must parse as a sequence of statements, which the JLL's `__init__()` runs.
normalize_init_block(::Nothing) = nothing
function normalize_init_block(code::AbstractString)
    isempty(strip(code)) && return nothing
    ex = try
        Meta.parse(string("begin\n", code, "\nend"))
    catch e
        throw(ArgumentError("`init_block` does not parse: $(sprint(showerror, e))"))
    end
    if Meta.isexpr(ex, (:incomplete, :error))
        throw(ArgumentError("`init_block` does not parse: $(ex.args[1])"))
    end
    return string(code)
end

# Helper functions for quickly packaging a few ExtractResults
PackageConfig(results::Vector{ExtractResult}; jll_name::AbstractString = default_jll_name(results), @nospecialize(kwargs...)) = PackageConfig(Dict(jll_name => results); kwargs...)
PackageConfig(result::ExtractResult; @nospecialize(kwargs...)) = PackageConfig([result]; kwargs...)

# Helper function for resynthesizing a `PackageConfig` out of some `ExtractResults`
# that are coming from Yggdrasil builders
function PackageConfig(config::PackageConfig, extractions::Dict{String,Vector{ExtractResult}})
    return PackageConfig(
        extractions;
        jll_name = config.name,
        version_series = config.version,
        extra_deps = config.extra_deps,
        julia_compat = config.julia_compat,
        augment_platform_block = config.augment_platform_block,
        init_block = config.init_block,
    )
end

AbstractBuildMeta(config::PackageConfig) = AbstractBuildMeta(config.named_extractions)
AbstractBuildMeta(named_extractions::Dict{String,Vector{ExtractResult}}) = AbstractBuildMeta(first(first(values(named_extractions))))

"""
    spec_hash(config::PackageConfig)

The content hash of a package: of its name, its packaging options and the
`spec_hash(::ExtractConfig)` of each of its extractions, whether or not its build was
skipped, so that a dry run computes the same hash.  It leaves out the JLL version, which
depends on the versions that the universe already holds.  Select packages by this hash
with `--package-hashes` (see `BuildMeta`).
"""
BinaryBuilderSources.spec_hash(config::PackageConfig) = config.spec_hash

function package_spec_hash(name::AbstractString, named_extractions::Dict{String,Vector{ExtractResult}},
                           extra_deps::Vector{PackageSpec}, julia_compat::String,
                           augment_platform_block::String, init_block::Union{Nothing,String})
    hash_buffer = IOBuffer()
    println(hash_buffer, "[package_metadata]")
    println(hash_buffer, "  name = $(name)")
    println(hash_buffer, "  julia_compat = $(julia_compat)")
    println(hash_buffer, "  augment_platform_block_hash = $(SHA1Hash(sha1(augment_platform_block)))")
    println(hash_buffer, "  init_block_hash = $(init_block === nothing ? nothing : SHA1Hash(sha1(init_block)))")
    println(hash_buffer, "  extra_deps = $(sort([string(dep.name) for dep in extra_deps]))")
    println(hash_buffer, "[extractions]")
    for extraction_name in sort(collect(keys(named_extractions)))
        extract_hashes = sort([string(spec_hash(er.config)) for er in named_extractions[extraction_name]])
        println(hash_buffer, "  $(extraction_name) = $(extract_hashes)")
    end
    hash_buffer = String(take!(hash_buffer))
    @debug("PackageConfig hash buffer:\n$(hash_buffer)")
    return SHA1Hash(sha1(hash_buffer))
end

# The extractions that `package!()` packages: those that were not skipped, leaving out
# names with none.  Only a package selected by its hash gets packaged while some of its
# extractions were skipped (see `should_skip(::PackageConfig)`).
function packaged_extractions(config::PackageConfig)
    named_extractions = Dict{String,Vector{ExtractResult}}()
    for (name, extractions) in config.named_extractions
        extractions = filter(er -> er.status != :skipped, extractions)
        if !isempty(extractions)
            named_extractions[name] = extractions
        end
    end
    return named_extractions
end

# We allow overriding the name, but default to the destination the extraction
# was aimed at, which is what the check in `PackageConfig` compares against.
default_jll_name(result::ExtractResult) = result.config.jll_name
default_jll_name(results::Vector{ExtractResult}) = default_jll_name(first(results))
default_jll_name(extractions::Dict{String,Vector{ExtractResult}}) = default_jll_name(first(values(extractions)))

# We allow overriding the version series, but default to `src_version`, if available.
function default_jll_version_series(result::ExtractResult)
    src_version = result.config.build.config.src_version
    try
        src_version = parse(VersionNumber, src_version)
    catch
        throw(ArgumentError("Cannot parse '$(src_version)' as a VersionNumber, must manually specify `version_series`"))
    end
    return VersionNumber(
        src_version.major,
        src_version.minor,
        0,
    )
end
default_jll_version_series(results::Vector{ExtractResult}) = default_jll_version_series(first(results))
default_jll_version_series(extractions::Dict{String,Vector{ExtractResult}}) = default_jll_version_series(first(values(extractions)))

function Base.show(io::IO, config::PackageConfig)
    print(io, "PackageConfig($(config.name), $(config.version))")
end

"""
    next_jll_version(universe::Universe, name::String, base::VersionNumber)

Given a JLL package name, look up the set of versions registered in the given `universe`
and choose the next available version according to the provided `base`.  The `base` is
a `VersionNumber` that specifies a major and minor series.  This function will then
return a `VersionNumber` with the same major and minor numbers, but a new `patch`
number that is not yet registered.  As an example, if the following versions are
registered in the given universe:

- v1.0.0
- v1.1.0
- v1.1.1
- v1.2.0

And the `base` is `v1.1.0`, the return value will be `v1.1.2`.  If the `base` is
given to be `v1.3.0`, the return value will be `v1.3.0`.
"""
function next_jll_version(universe::Universe, name::String, base::VersionNumber)
    # Get list of all registered versions
    return next_jll_version(
        get_package_versions(universe, name),
        base,
    )
end

function next_jll_version(versions::Union{Nothing,Vector{VersionNumber}}, base::VersionNumber)
    # If this JLL didn't exist before, return `base`
    if versions === nothing
        return base
    end

    # Find version numbers of the same series:
    same_series = filter(v -> v.major == base.major && v.minor == base.minor, versions)
    if isempty(same_series)
        # If there are no other version numbers of the same series, just return `base`
        return base
    end

    # Otherwise, take the maximum version, add one to the patch, and return that.
    max_ver = maximum(same_series)
    return VersionNumber(
        max_ver.major,
        max_ver.minor,
        max_ver.patch + 1,
    )
end

"""
    JLLPackageDependencies(result::ExtractResult, extra_deps::Vector{PackageSpec};
                           julia_compat)

The dependencies of the JLL that packages `result`, whose `julia` compat specifier is
`julia_compat`: the `JLLSource`s among the default target's `dependencies`, and
`extra_deps`.  Each `JLLSource` gets the `[compat]` entry given by `jll_compat()`: its
explicit `compat`, or else for a stdlib a bound admitting every version that the
Julia versions allowed by `julia_compat` ship, or else a bound on the version it
resolved to, as recorded by the build (see `dependency_versions()`).  A cached build whose cache
entry doesn't carry those versions falls back to the version the dependency was
requested at, if it was requested at an exact version, and to no bound at all
otherwise.
"""
function JLLPackageDependencies(result::ExtractResult, extra_deps::Vector{PackageSpec};
                                julia_compat::AbstractString)
    # Get list of JLLSources installed in this target's prefix
    build_result = result.config.build
    build_config = build_result.config
    target_jll_deps = filter(d -> isa(d, JLLSource), get_default_target_spec(build_config).dependencies)
    recorded_versions = something(build_result.dependency_versions, Dict{String,VersionNumber}())

    deps = JLLPackageDependency[]
    for jll in target_jll_deps
        version = get(recorded_versions, jll.package.name, resolved_dependency(build_config, jll).package.version)
        compat = jll_compat(jll, version; julia_compat)
        if compat === nothing
            @warn("No resolved version recorded for $(jll.package.name), not recording a compat bound for it", build=build_config)
            compat = "*"
        end
        push!(deps, JLLPackageDependency(jll.package.name, jll.package.uuid, compat))
    end
    for pkg in extra_deps
        push!(deps, JLLPackageDependency(pkg.name, pkg.uuid))
    end
    return deps
end

function JLLSourceRecords(result::ExtractResult)
    build_result = result.config.build
    # Builds record these while their sources are on disk, and the build cache carries
    # them along, so a cached build needs no sources to be packaged.
    if build_result.source_records !== nothing
        return build_result.source_records
    end

    # A cached build whose cache entry has no source records: fetch the sources, as
    # `content_hash()` needs them on disk.
    build_config = build_result.config
    sources = build_config.source_trees[source_prefix()]
    prepare_source_tree(build_config, source_prefix(), sources)
    return source_records(build_config)
end

function JLLProducts(result::ExtractResult)
    products = AbstractJLLProduct[]
    for product in result.config.products
        # Skip library products, as those were translated by the auditor
        if isa(product, LibraryProduct) || isa(product, StaticLibraryProduct)
            continue
        end

        push!(products, 
            # Convert from ExecutableProduct/FileProduct to JLLProduct types
            AbstractJLLProduct(
                product,
                artifact_path(result);
                # Use the environment block from our BuildResult to locate them
                env=result.config.build.env,
                # If we've built some kind of compiler, look for binaries
                # that match the host platform.
                platform=host_if_crossplatform(result.config.platform)
            )
        )
    end

    # Copy over the library products that were translated by the auditor
    append!(products, result.jll_lib_products)
    return products
end

function JLLBuildLicenses(result::ExtractResult)
    licenses_dir = joinpath(artifact_path(result), "share", "licenses")
    if !isdir(licenses_dir)
        throw(ArgumentError("No `share/licenses/` directory in extraction!"))
    end

    package_name = readdir(licenses_dir)
    if length(package_name) != 1
        throw(ArgumentError("More than one directory in `share/licenses/`: $(package_name)"))
    end
    package_name = only(package_name)

    filenames = readdir(joinpath(licenses_dir, package_name))
    return [JLLBuildLicense(f, String(read(joinpath(licenses_dir, package_name, f)))) for f in filenames]
end



"""
    add_os_version(platform::AbstractPlatform, target_spec::BuildTargetSpec)

Adds an `os_version` tag to `platform` according to the runtimes built against
in `target_spec`.  Currently this is only done for macOS and FreeBSD but
it is very possible this will be extended to glibc Linux in the future.

This is done automatically as part of the `package!()` call.  There does not
yet exist a way to opt out of this.
"""
function add_os_version(platform::Platform, target_spec::BuildTargetSpec)
    if os_version(platform) !== nothing
        return platform
    end

    # Make a copy, since we actually modify `platform` here.
    platform = parse(Platform, triplet(platform))

    if Sys.isapple(platform)
        libc_jll_name = "macOSSDK_jll"
        version_map = macos_kernel_version
    elseif Sys.isfreebsd(platform)
        libc_jll_name = "FreeBSDSysroot_jll"
    else
        # Other platforms don't do versioning yet
        return platform
    end

    for toolchain in target_spec.toolchains
        if !isa(toolchain, CToolchain) && !isa(toolchain, BinutilsToolchain)
            continue
        end

        tenv = toolchain_env(toolchain, "")
        if haskey(tenv, "MACOSX_DEPLOYMENT_TARGET")
            # Get the version that the JLL corresponds to, and return!
            platform["os_version"] = string(version_map(tenv["MACOSX_DEPLOYMENT_TARGET"]))
            return platform
        end

        if haskey(tenv, "FREEBSD_TARGET_SDK")
            platform["os_version"] = tenv["FREEBSD_TARGET_SDK"]
            return platform
        end
    end

    # Unable to find an OS version, that's fine!
    return platform
end
add_os_version(any::AnyPlatform, ::BuildTargetSpec) = any
function add_os_version(cp::CrossPlatform, target_spec::BuildTargetSpec)
    return CrossPlatform(add_os_version(cp.host, target_spec) => cp.target)
end

function JLLGenerator.JLLBuildInfo(name::String, result::ExtractResult, extra_deps::Vector{PackageSpec};
                                    julia_compat::AbstractString,
                                    init_def::Union{Nothing,String} = nothing)
    if result.status ∉ (:success, :cached)
        throw(ArgumentError("Cannot package failing result: $(result)"))
    end
    build_config = result.config.build.config

    return JLLBuildInfo(;
        src_version = build_config.src_version,
        deps = JLLPackageDependencies(result, extra_deps; julia_compat),
        # Encode all sources that are mounted in `/workspace/srcdir`
        sources = JLLSourceRecords(result),
        platform = add_os_version(result.config.platform, result.config.target_spec),
        name,
        # TODO: Add links to our eventual deployment target
        artifact = JLLArtifactBinding(
            treehash = SHA1Hash(result.artifact),
            download_sources = [],
        ),
        # Add our "auxilliary artifacts"
        auxilliary_artifacts = Dict(
            "build_log" => JLLArtifactBinding(;
                treehash = result.config.build.log_artifact,
                download_sources = []
            ),
            "extract_log" => JLLArtifactBinding(;
                treehash = result.log_artifact,
                download_sources = []
            ),
        ),
        licenses = JLLBuildLicenses(result),
        products = JLLProducts(result),
        init_def,
    )
end

@trace_function args=(jll_name=config.name,) function package!(config::PackageConfig; verbose::Bool = AbstractBuildMeta(config).verbose)
    meta = AbstractBuildMeta(config)
    meta.packagings[config] = nothing

    if should_skip(config, verbose)
        result = PackageResult_skipped(config)
        meta.packagings[config] = result
        return result
    end

    packaged = packaged_extractions(config)

    # Merge all our timer outputs into a single, final, timer output.
    to = TimerOutput()
    for (_, extractions) in packaged
        for extraction in extractions
            merge!(to, extraction.config.to)
        end
    end

    with_trace(meta, "bb2.package_phase"; to, timer_name="package", args=(jll_name=config.name,)) do
        builds = with_trace(meta, "bb2.jll_build_infos"; to=nothing) do; vcat(
            ([JLLBuildInfo(name, extraction, config.extra_deps; config.julia_compat, init_def = config.init_block) for extraction in extractions] for (name, extractions) in packaged)...,
        ); end
        with_trace(meta, "bb2.audit_package"; to=nothing) do
            audit_package!(config.name, config.julia_compat, packaged)
        end
        jll = JLLInfo(;
            name = config.name,
            version = config.version,
            builds,
            julia_compat = config.julia_compat,
            platform_augmentation_code = config.augment_platform_block,
        )

        with_trace(meta, "bb2.register_jll"; to, timer_name="register_jll!", args=(jll_name=config.name,)) do
            # Register this JLL out into our universe
            register_jll!(meta.universe, jll; verbose, meta)
        end
    end

    # Finalize the timer by stopping the clock, and inserting complements
    TimerOutputs.disable_timer!(to)
    TimerOutputs.complement!(to)

    result = PackageResult(
        config,
        :success,
        to,
    )
    meta.packagings[config] = result
    return result
end
