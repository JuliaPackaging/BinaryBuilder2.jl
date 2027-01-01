export ExtractResult, ExtractResultSource

struct ExtractResult
    # Link back to the originating ExtractResult
    config::ExtractConfig

    # The overall status of the build.  One of [:successful, :failed, :errored, :cached, :skipped]
    status::Symbol

    # If `status` is `:errored`, this should contain the exception that was thrown during execution
    # This generally denotes a bug.
    exception::Union{Nothing,Exception}

    # Treehash that represents the packaged output for the given config
    # On a failed/skipped build, this may be the special all-zero artifact hash.
    artifact::Union{Nothing,SHA1Hash}

    # Treehash that represents the packaged log files for the given config
    log_artifact::Union{Nothing,SHA1Hash}

    # Treehashes of the components that were split out of `artifact`, by name
    components::Dict{String,SHA1Hash}

    # The audit result.  It can be nothing if this is a failed or cached build
    audit_result::Union{Nothing,AuditResult}

    # The JLL library product structure, comes from `audit_result`.
    jll_lib_products::Vector{AbstractJLLProduct}

    # What the extracted binaries need from their runtime, comes from `audit_result`
    # (or the build cache).  `nothing` for failed or skipped extractions.
    runtime_requirements::Union{Nothing,RuntimeRequirements}

    # Logs generated during this extraction (audit logs, mostly)
    extract_log::String

    function ExtractResult(config::ExtractConfig,
                           status::Symbol,
                           exception::Union{Nothing,Exception},
                           artifact::Union{Base.SHA1,SHA1Hash,Nothing},
                           log_artifact::Union{Base.SHA1,SHA1Hash,Nothing},
                           audit_result::Union{Nothing,AuditResult},
                           jll_lib_products::Vector{<:AbstractJLLProduct},
                           runtime_requirements::Union{Nothing,RuntimeRequirements},
                           extract_log::String;
                           components::Dict{String,SHA1Hash} = Dict{String,SHA1Hash}())
        return new(
            config,
            status,
            exception,
            artifact !== nothing ? SHA1Hash(artifact) : nothing,
            log_artifact !== nothing ? SHA1Hash(log_artifact) : nothing,
            components,
            audit_result,
            jll_lib_products,
            runtime_requirements,
            extract_log,
        )
    end
end
AbstractBuildMeta(result::ExtractResult) = AbstractBuildMeta(result.config)

function ExtractResult_cached(config::ExtractConfig, artifact::Union{Base.SHA1,SHA1Hash}, log_artifact::Union{Base.SHA1,SHA1Hash}, jll_lib_products::Vector{<:AbstractJLLProduct}, runtime_requirements::RuntimeRequirements;
                              components::Dict{String,SHA1Hash} = Dict{String,SHA1Hash}())
    build_config = config.build.config
    extract_log = joinpath(artifact_path(build_config.meta.universe, log_artifact), "$(build_config.src_name)-extract.log")
    return ExtractResult(
        config,
        :cached,
        nothing,
        artifact,
        log_artifact,
        nothing,
        jll_lib_products,
        runtime_requirements,
        String(read(extract_log));
        components,
    )
end

function ExtractResult_skipped(config::ExtractConfig)
    return ExtractResult(
        config,
        :skipped,
        nothing,
        nothing,
        nothing,
        nothing,
        AbstractJLLProduct[],
        nothing,
        "",
    )
end

function export_archive(result::ExtractResult)
    meta = AbstractBuildMeta(result)
    # If we've been asked to immediately archive our output, do so now
    if meta.archive_dir !== nothing
        export_archive(
            meta.build_cache,
            spec_hash(result.config.build.config),
            spec_hash(result.config),
            meta.archive_dir,
        )
    end
end

function Base.show(io::IO, result::ExtractResult)
    build_config = result.config.build.config
    color = status_style(result.status)
    print(io, styled"ExtractResult($(build_config.src_name), $(build_config.src_version), $(target_platform_string(build_config))) ({$(color):$(result.status)})")
end

Artifacts.artifact_path(result::ExtractResult) = artifact_path(result.config.build.config.meta.universe, result.artifact)
function Sandbox.SandboxConfig(result::ExtractResult; scratch_dir::String = mktempdir(), @nospecialize(kwargs...))
    meta = AbstractBuildMeta(result)
    mounts = copy(result.config.build.mounts)
    mounts["/workspace/logs/build"] = MountInfo(artifact_path(meta.universe, result.config.build.log_artifact), MountType.ReadOnly)
    mounts["/workspace/logs/extract"] = MountInfo(artifact_path(meta.universe, result.log_artifact), MountType.ReadOnly)
    return SandboxConfig(result.config, artifact_path(result), mounts; scratch_dir, env=result.config.build.env)
end
function runshell(result::ExtractResult; verbose::Bool = false, shell::Cmd = `/bin/bash`)
    mktempdir() do scratch_dir
        run(result.config.build.exe, SandboxConfig(result; verbose, scratch_dir), ignorestatus(shell))
    end
end

"""
    ExtractResultSource(result::ExtractResult)

This is an advanced source that is used to directly mount an `ExtractResult`
as a source for a further build.  This is useful when an intermediate build is
not meant to become a published JLL, but is merely intended to be used as
a target/host dependency during the build of a larger JLL.

If in a large multi-stage build you want to use some smaller JLL that is built
as a part of the larger build, you should generally use
`JLLSource(::PackageResult)` instead once the smaller piece has been packaged.
This works because all packaged JLLs are registered into the same universe.

The source includes any components that were split out of the extraction.
"""
function ExtractResultSource(result::ExtractResult, target::String = "")
    path = artifact_path(result)
    if !isempty(result.components)
        universe = AbstractBuildMeta(result).universe
        trees = [path; [artifact_path(universe, hash) for hash in values(result.components)]]
        # Put the components back together with the main artifact
        merged_hash = in_universe(universe) do env
            Pkg.Artifacts.create_artifact() do dir
                for tree in trees
                    BinaryBuilderSources.cptree(tree, dir, false)
                end
            end
        end
        path = artifact_path(universe, merged_hash)
    end
    return DirectorySource(path; target)
end

"""
    export_jll_lib_products(products, runtime_requirements, jlp_path)

Write an extraction's library products and runtime requirements to the `.jlp`
TOML file `jlp_path`; `import_jll_lib_products()` reads them back.
"""
function export_jll_lib_products(products::Vector{<:AbstractJLLProduct}, runtime_requirements::RuntimeRequirements, jlp_path::String)
    toml_io = IOBuffer()
    TOML.print(toml_io, Dict(
        "jll_lib_products" => generate_toml_dict.(products),
        "runtime_requirements" => generate_toml_dict(runtime_requirements),
    ))
    jll_lib_product_str = String(take!(toml_io))
    if filesize(jlp_path) != length(jll_lib_product_str)
        open(jlp_path; write=true) do jlp_io
            write(jlp_io, jll_lib_product_str)
        end
    end
end

"""
    import_jll_lib_products(jlp_path)

Read the `(jll_lib_products, runtime_requirements)` that `export_jll_lib_products()`
wrote to `jlp_path`.  Throws if either is missing.
"""
function import_jll_lib_products(jlp_path::String)
    d = TOML.parsefile(jlp_path)
    return (
        parse_toml_dict.(AbstractJLLProduct, d["jll_lib_products"]),
        parse_toml_dict(RuntimeRequirements, d["runtime_requirements"]),
    )
end
