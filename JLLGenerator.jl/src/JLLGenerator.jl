module JLLGenerator

using Pkg, MultiHashParsing, StructEquality, TOML, SHA, Reexport, LicenseCheck
import Base: UUID
@reexport using BinaryBuilderPlatformExtensions

export JLLInfo, JLLBuildInfo, JLLSourceRecord, JLLArtifactSource, JLLLibraryDep,
       AbstractJLLProduct, JLLExecutableProduct, JLLFileProduct, JLLLibraryProduct,
       JLLStaticLibraryProduct, JLLPackageDependency, JLLArtifactBinding, JuliaBundledPath,
       AbstractProducts, JLLBuildLicense, generate_jll, generate_toml_dict, parse_toml_dict

include("RTLD_flags.jl")
include("PkgCompatHacks.jl")
include("LicenseTexts.jl")

# Helper function for creating empty typed arrays
empty_convert(T, x) = isempty(x) ? T[] : x

"""
    AbstractJLLProduct

JLLProducts are similar to those found in the `BinaryBuilderProducts` package, but
optimized to only hold the bare information necessary to generate a JLL package.
"""
abstract type AbstractJLLProduct; end

# Further names under which a JLL exports a product (e.g. `lzma` for `xz`, or
# `libncurses` for `libncursesw`), each bound to the very same object and path.
function check_aliases(varname::Symbol, aliases)
    aliases = Symbol.(aliases)
    if varname ∈ aliases || !allunique(aliases)
        throw(ArgumentError("Aliases $(aliases) of '$(varname)' must be unique, and differ from its name"))
    end
    return aliases
end

# The `aliases` entry of a product's TOML dict, written only when there are any
function add_aliases!(d::Dict, aliases::Vector{Symbol})
    if !isempty(aliases)
        d["aliases"] = string.(aliases)
    end
    return d
end
parse_aliases(d) = Symbol.(get(d, "aliases", String[]))

@struct_hash_equal struct JLLExecutableProduct <: AbstractJLLProduct
    varname::Symbol
    path::String
    aliases::Vector{Symbol}

    function JLLExecutableProduct(varname, path; aliases = Symbol[])
        varname = Symbol(varname)
        return new(varname, path, check_aliases(varname, aliases))
    end
end

function generate_toml_dict(ep::JLLExecutableProduct)
    return add_aliases!(Dict{String,Any}(
        "type" => "executable",
        "name" => string(ep.varname),
        "path" => ep.path,
    ), ep.aliases)
end
function parse_toml_dict(::Type{JLLExecutableProduct}, d)
    return JLLExecutableProduct(
        Symbol(d["name"]),
        d["path"];
        aliases = parse_aliases(d),
    )
end

@struct_hash_equal struct JLLFileProduct <: AbstractJLLProduct
    varname::Symbol
    path::String
    aliases::Vector{Symbol}

    function JLLFileProduct(varname, path; aliases = Symbol[])
        varname = Symbol(varname)
        return new(varname, path, check_aliases(varname, aliases))
    end
end

function generate_toml_dict(fp::JLLFileProduct)
    return add_aliases!(Dict{String,Any}(
        "type" => "file",
        "name" => string(fp.varname),
        "path" => fp.path,
    ), fp.aliases)
end
function parse_toml_dict(::Type{JLLFileProduct}, d)
    return JLLFileProduct(
        Symbol(d["name"]),
        d["path"];
        aliases = parse_aliases(d),
    )
end

"""
    JLLLibraryDep

An idealization of a dependency edge from one library to another, denoting the
module name and library varname of the dependee.  If the module name is `nothing`
it is assumed to be the current module.
"""
struct JLLLibraryDep
    mod::Union{Nothing,Symbol}
    varname::Symbol

    function JLLLibraryDep(mod, varname)
        if mod !== nothing
            mod = Symbol(mod)
        end
        return new(mod, Symbol(varname))
    end
end

# Technically not generating/parsing a dict but a string
function generate_toml_dict(dp::JLLLibraryDep)
    if dp.mod === nothing
        return string(dp.varname)
    else
        return string(dp.mod, ".", dp.varname)
    end
end
function parse_toml_dict(::Type{JLLLibraryDep}, s)
    pieces = split(s, ".")
    if length(pieces) == 1
        return JLLLibraryDep(nothing, pieces[1])
    elseif length(pieces) == 2
        return JLLLibraryDep(pieces[1], pieces[2])
    else
        throw(ArgumentError("Invalid dependency name '$(s)', should be of the form 'module.libname'!"))
    end
end

@struct_hash_equal struct JLLLibraryProduct <: AbstractJLLProduct
    varname::Symbol
    path::String
    deps::Vector{JLLLibraryDep}
    # System libraries this links against, by linker library name
    # (e.g. `m`, `gcc_s`, `System`, `framework:CoreFoundation`).
    system_deps::Vector{String}
    soname::String
    flags::Vector{Symbol}
    on_load_callback::Union{Nothing,Symbol}
    # Never `dlopen()` this library eagerly in the JLL's `__init__()`
    dont_dlopen::Bool
    # Further names for this same library (e.g. `libncurses` for `libncursesw`)
    aliases::Vector{Symbol}

    function JLLLibraryProduct(varname, path, deps, system_deps;
                               flags = rtld_symbols(default_rtld_flags),
                               soname = basename(path),
                               on_load_callback = nothing,
                               dont_dlopen::Bool = false,
                               aliases = Symbol[])
        if isa(flags, UInt32)
            flags = rtld_symbols(flags)
        end
        aliases = check_aliases(Symbol(varname), aliases)
        return new(varname, path, deps, system_deps, soname, flags, on_load_callback, dont_dlopen, aliases)
    end
end

function generate_toml_dict(lp::JLLLibraryProduct)
    d = Dict(
        "type" => "library",
        "name" => string(lp.varname),
        "linkage" => "dynamic",
        "path" => lp.path,
        "deps" => generate_toml_dict.(lp.deps),
        "soname" => lp.soname,
        "flags" => string.(lp.flags),
    )
    if lp.on_load_callback !== nothing
        d["on_load_callback"] = string(lp.on_load_callback)
    end
    if lp.dont_dlopen
        d["dont_dlopen"] = true
    end
    if !isempty(lp.system_deps)
        d["system_deps"] = copy(lp.system_deps)
    end
    return add_aliases!(d, lp.aliases)
end
function parse_toml_dict(::Type{JLLLibraryProduct}, d)
    linkage = get(d, "linkage", "dynamic")
    if linkage != "dynamic"
        throw(ArgumentError("Invalid linkage '$(linkage)' for library '$(d["name"])'; expected \"dynamic\""))
    end
    on_load_callback = nothing
    if haskey(d, "on_load_callback")
        on_load_callback = Symbol(d["on_load_callback"])
    end
    return JLLLibraryProduct(
        Symbol(d["name"]),
        d["path"],
        [parse_toml_dict(JLLLibraryDep, d) for d in d["deps"]],
        get(d, "system_deps", String[])::Vector{String};
        soname = d["soname"],
        flags = Symbol.(d["flags"]),
        on_load_callback,
        dont_dlopen = get(d, "dont_dlopen", false)::Bool,
        aliases = parse_aliases(d),
    )
end

# JLLLibraryProduct, but for static libraries.
@struct_hash_equal struct JLLStaticLibraryProduct <: AbstractJLLProduct
    varname::Symbol
    path::String
    deps::Vector{JLLLibraryDep}
    system_deps::Vector{String}
    # Name of the auxiliary artifact holding this library, or `nothing` for the main one
    component::Union{Nothing,String}

    function JLLStaticLibraryProduct(varname, path;
                                     deps = JLLLibraryDep[],
                                     system_deps = String[],
                                     component = nothing)
        return new(Symbol(varname), String(path),
                   empty_convert(JLLLibraryDep, deps),
                   empty_convert(String, String[string(d) for d in system_deps]),
                   component === nothing ? nothing : String(component))
    end
end

# The auxiliary artifact holding a product, or `nothing` for the main one.  LazyJLLWrappers
# looks for everything but static libraries in the main one.
component_name(p::AbstractJLLProduct) = nothing
component_name(p::JLLStaticLibraryProduct) = p.component

function generate_toml_dict(sp::JLLStaticLibraryProduct)
    d = Dict(
        "type" => "library",
        "name" => string(sp.varname),
        "linkage" => "static",
        "path" => sp.path,
        "deps" => generate_toml_dict.(sp.deps),
        "system_deps" => sp.system_deps,
    )
    if sp.component !== nothing
        d["component"] = sp.component
    end
    return d
end
function parse_toml_dict(::Type{JLLStaticLibraryProduct}, d)
    linkage = get(d, "linkage", "dynamic")
    if linkage != "static"
        throw(ArgumentError("Invalid linkage '$(linkage)' for static library '$(d["name"])'; expected \"static\""))
    end
    return JLLStaticLibraryProduct(
        Symbol(d["name"]),
        d["path"];
        deps = [parse_toml_dict(JLLLibraryDep, dep) for dep in get(d, "deps", String[])],
        system_deps = String[string(sd) for sd in get(d, "system_deps", String[])],
        component = get(d, "component", nothing),
    )
end

function parse_toml_dict(::Type{AbstractJLLProduct}, d)
    if d["type"] == "executable"
        return parse_toml_dict(JLLExecutableProduct, d)
    elseif d["type"] == "file"
        return parse_toml_dict(JLLFileProduct, d)
    elseif d["type"] == "library"
        linkage = get(d, "linkage", "dynamic")
        if linkage == "dynamic"
            return parse_toml_dict(JLLLibraryProduct, d)
        elseif linkage == "static"
            return parse_toml_dict(JLLStaticLibraryProduct, d)
        else
            throw(ArgumentError("Invalid linkage '$(linkage)' for library '$(d["name"])'; expected \"dynamic\" or \"static\""))
        end
    else
        throw(ArgumentError("Unknown JLL product type '$(d["type"])'"))
    end
end

"""
    JLLSourceRecord

A simplified record of where a particular source came from, tracking the URL and
content hash.
"""
struct JLLSourceRecord
    url::String
    treehash::MultiHash

    function JLLSourceRecord(url, treehash)
        return new(string(url), MultiHash(treehash))
    end
end

function generate_toml_dict(js::JLLSourceRecord)
    return Dict(
        "url" => js.url,
        "treehash" => string(js.treehash),
    )
end

function parse_toml_dict(::Type{JLLSourceRecord}, d)
    return JLLSourceRecord(
        d["url"],
        d["treehash"],
    )
end

"""
    JLLArtifactSource

A simplified record of where a particular artifact can be downloaded from,
tracking the URL and tarball hash.
"""
struct JLLArtifactSource
    url::String
    tarball_hash::SHA256Hash

    function JLLArtifactSource(url, tarball_hash)
        return new(string(url), MultiHash(tarball_hash))
    end
end

function generate_toml_dict(jas::JLLArtifactSource)
    return Dict(
        "url" => jas.url,
        "tarball_hash" => string(jas.tarball_hash),
    )
end

function parse_toml_dict(::Type{JLLArtifactSource}, d)
    return JLLArtifactSource(
        d["url"],
        d["tarball_hash"],
    )
end

"""
    JLLPackageDependency

A representation of a package that is required for this JLL to operate,
if `compat` is not given, defaults to `"*"`.
"""
struct JLLPackageDependency
    name::Symbol
    uuid::UUID
    compat::String

    function JLLPackageDependency(name, uuid = nothing, compat = "*")
        if uuid === nothing
            # Immediately try to get a UUID, or fall back to the default autogenerated JLL UUID
            uuids = unique(Pkg.Types.registered_uuids(
                Pkg.Types.Context().registries,
                string(name),
            ))
            if isempty(uuids)
                uuid = jll_specific_uuid5(uuid_package, "$(name)_jll")
            elseif length(uuids) > 1
                throw(ArgumentError("More than one '$(name)_jll' package registered?!"))
            else
                uuid = only(uuids)
            end
        end

        return new(
            Symbol(name),
            UUID(uuid),
            string(compat),
        )
    end
end

function generate_toml_dict(jpd::JLLPackageDependency)
    return Dict(
        "name" => string(jpd.name),
        "uuid" => string(jpd.uuid),
        "compat" => jpd.compat,
    )
end

function parse_toml_dict(::Type{JLLPackageDependency}, d)
    return JLLPackageDependency(
        d["name"],
        d["uuid"],
        d["compat"],
    )
end


@struct_hash_equal struct JLLArtifactBinding
    treehash::SHA1Hash
    download_sources::Vector{JLLArtifactSource}

    function JLLArtifactBinding(treehash, download_sources)
        return new(SHA1Hash(treehash), empty_convert(JLLArtifactSource, download_sources))
    end
end

function JLLArtifactBinding(;treehash, download_sources=[])
    return JLLArtifactBinding(treehash, download_sources)
end

function generate_toml_dict(info::JLLArtifactBinding)
    d = Dict(
        "treehash" => string(info.treehash),
        "download_sources" => generate_toml_dict.(info.download_sources),
    )
    return d
end

function parse_toml_dict(::Type{JLLArtifactBinding}, d::Dict)
    return JLLArtifactBinding(;
        treehash = MultiHash(d["treehash"]),
        download_sources = [parse_toml_dict(JLLArtifactSource, p) for p in d["download_sources"]],
    )
end


"""
    JuliaBundledPath

The products of a build that ships inside the Julia distribution rather than in an
artifact, as Julia's own pseudo-JLLs do. The `bundled_path` can be "private_shlibdir",
"private_bindir", or "private_libdir".
"""
@struct_hash_equal struct JuliaBundledPath
    bundled_path::String

    function JuliaBundledPath(bundled_path)
        return new(String(bundled_path))
    end
end

function JuliaBundledPath(; bundled_path)
    return JuliaBundledPath(bundled_path)
end

function generate_toml_dict(info::JuliaBundledPath)
    return Dict(
        "bundled_path" => info.bundled_path,
    )
end

function parse_toml_dict(::Type{JuliaBundledPath}, d::Dict)
    return JuliaBundledPath(;
        bundled_path = d["bundled_path"],
    )
end

function parse_artifact_dict(d::Dict)
    binds_artifact = haskey(d, "treehash") || haskey(d, "download_sources")
    is_bundled = haskey(d, "bundled_path")
    if binds_artifact && is_bundled
        throw(ArgumentError("This `artifact` table binds an artifact and also names a bundled path; it must do one or the other!"))
    elseif binds_artifact
        return parse_toml_dict(JLLArtifactBinding, d)
    elseif is_bundled
        return parse_toml_dict(JuliaBundledPath, d)
    else
        keylist = join(repr.(sort(collect(string.(keys(d))))), ", ")
        throw(ArgumentError("Unrecognized `artifact` table with keys [$(keylist)]; expected a `treehash` or a `bundled_path`!"))
    end
end


"""
    JLLBuildLicense

Describes the license a JLL build is released under.  Contains a `filename`, and the
full `license_text`, which gets written out to `\${jll_prefix}/licenses/\${filename}`.
The `license_type` is the SPDX identifier of the license, if any exists.  This can be
automatically determined by a convenience constructor, using `LicenseCheck`.
"""
@struct_hash_equal struct JLLBuildLicense
    filename::String
    license_text::String
    license_type::Union{Nothing,String}
end

"""
    JLLBuildLicense(filename::String, license_text::String)

Helper to construct a new JLLBuildLicense and use `LicenseCheck` to auto-guess
what type of license is contained within `license_text`.
"""
function JLLBuildLicense(filename::String, license_text::String)
    # Dodge annoying `go` limitation on aarch64-apple-darwin
    # X-ref: https://github.com/ericphanson/LicenseCheck.jl/issues/11
    if Sys.isapple()
        result = (;licenses_found=[])
    else
        result = licensecheck(license_text)
    end
    if length(result.licenses_found) != 1
        return JLLBuildLicense(filename, license_text, nothing)
    end
    return JLLBuildLicense(filename, license_text, only(result.licenses_found))
end

function generate_toml_dict(license::JLLBuildLicense)
    d = Dict(
        "filename" => license.filename,
        "license_text" => license.license_text,
    )
    if license.license_type !== nothing
        d["license_type"] = license.license_type
    end
    return d
end
function parse_toml_dict(::Type{JLLBuildLicense}, d::Dict)
    return JLLBuildLicense(
        d["filename"],
        d["license_text"],
        get(d, "license_type", nothing),
    )
end


"""
    defines_function(ex, name::Symbol)

Return whether the top-level expression `ex` (possibly a `begin ... end` block)
defines a method of the function `name`.
"""
function defines_function(ex, name::Symbol)
    if Meta.isexpr(ex, :block)
        return any(arg -> defines_function(arg, name), ex.args)
    end
    if Meta.isexpr(ex, (:function, :(=))) && !isempty(ex.args)
        sig = ex.args[1]
        while Meta.isexpr(sig, (:where, :(::)))
            sig = sig.args[1]
        end
        return Meta.isexpr(sig, :call) && sig.args[1] === name
    end
    return false
end

"""
    check_init_def(code::String)

Throw an `ArgumentError` unless `code`, a JLL's `init_def`, parses as a sequence of
complete statements.  The wrapper splices those statements into the JLL's `__init__()`.
"""
function check_init_def(code::String)
    ex = try
        Meta.parse(string("begin\n", code, "\nend"))
    catch e
        throw(ArgumentError("`init_def` does not parse: $(sprint(showerror, e))"))
    end
    if Meta.isexpr(ex, (:incomplete, :error))
        throw(ArgumentError("`init_def` does not parse: $(ex.args[1])"))
    end
    return nothing
end

"""
    JLLBuildInfo

A structure representing all platform-specific information in a JLL.  This structure is
essentially a distillation of the `BuildResult/ExtractResult` structures in `BinaryBuilder2`, but
is distinct in order to maintain separation between the two packages, and to make it
easier for non-BinaryBuilder2 users to make use of this package if needed.
"""
@struct_hash_equal struct JLLBuildInfo
    # Version of the upstream source that was built (doesn't have to even be a VersionNumber)
    # It's a little strange if this is different across platforms, but it's technically
    # allowable for projects such as p7zip where we install a completely different project's
    # binaries for Windows, and they're versioned completely separately.
    src_version::String

    # The platform this is built for
    platform::AbstractPlatform

    # The name of this build
    name::String

    # The location where the products are to be found: either bound
    # to an artifact, or bundled with Julia (stdlib pseudo-JLLs).
    artifact::Union{JLLArtifactBinding,JuliaBundledPath}
    auxiliary_artifacts::Dict{String,JLLArtifactBinding}

    # List of products in cut-down JLL format
    products::Vector{<:AbstractJLLProduct}

    # A list of JLL dependencies that must be available to use this JLL
    # Each element can be just a symbol, or a symbol and a version spec string
    deps::Vector{JLLPackageDependency}

    # A list of sources as `(source_url, hash)` pairs
    sources::Vector{JLLSourceRecord}

    # The license this build is released under
    licenses::Vector{JLLBuildLicense}

    # Whether this artifact should be considered lazy
    lazy::Bool

    # on-callback function definitions in the form of `func_name => code_as_string`
    callback_defs::Dict{Symbol,String}

    # __init__ snippet definition as a string, or `nothing` if not needed.
    init_def::Union{Nothing,String}

    function JLLBuildInfo(src_version, platform, name, artifact, auxiliary_artifacts,
                          products, deps, sources, licenses, lazy, callback_defs, init_def)
        # Libraries should be unique up to their 'linkage'
        seen_linkages = Dict{Tuple{Symbol,String},Bool}()
        for p in products
            if isa(p, JLLLibraryProduct) || isa(p, JLLStaticLibraryProduct)
                linkage = isa(p, JLLStaticLibraryProduct) ? "static" : "dynamic"
                if haskey(seen_linkages, (p.varname, linkage))
                    throw(ArgumentError("Library '$(p.varname)' is described by more than one `linkage = \"$(linkage)\"` entry for platform '$(triplet(platform))'!"))
                end
                seen_linkages[(p.varname, linkage)] = true
            end
        end

        # An alias names the same thing as its product, so may name nothing else
        exported = [p for p in products if !isa(p, JLLStaticLibraryProduct)]
        for p in exported, alias in exported_aliases(p)
            if count(op -> alias ∈ exported_names(op), exported) > 1
                throw(ArgumentError("Alias '$(alias)' of '$(p.varname)' is also the name of another product for platform '$(triplet(platform))'!"))
            end
        end

        # A product may only live in an auxiliary artifact that exists
        for p in products
            component = component_name(p)
            if component !== nothing && component ∉ keys(auxiliary_artifacts)
                throw(ArgumentError("Product '$(p.varname)' is in auxiliary artifact '$(component)', but no such artifact exists for platform '$(triplet(platform))'!"))
            end
        end

        # Quick verification of dependency structure, to ensure we're not incoherent.
        for p in products
            if isa(p, JLLLibraryProduct) || isa(p, JLLStaticLibraryProduct)
                for d in p.deps
                    # A "nothing" module means it's an intra-package dependency
                    if d.mod === nothing
                        # Check to ensure we have another library product with that name:
                        if !any(op.varname == d.varname for op in products)
                            throw(ArgumentError("Product '$(p.varname)' depends on '$(d.varname)' in the same JLL, but no such library product exists for platform '$(triplet(platform))'!"))
                        end
                    else
                        # Check to ensure we've declared a dependency on `d.mod`
                        if d.mod ∉ [d.name for d in deps]
                            throw(ArgumentError("Product '$(p.varname)' depends on '$(d.mod).$(d.varname)', but '$(d.mod)' is not in the top-level list of dependencies!"))
                        end
                    end
                end

                if isa(p, JLLLibraryProduct) && p.on_load_callback !== nothing
                    if p.on_load_callback ∉ keys(callback_defs)
                        throw(ArgumentError("Product '$(p.varname)' references on-load callback '$(p.on_load_callback)', but matching definition not found!"))
                    end
                end
            end
        end

        # The wrapper `Meta.parse()`s each callback definition into its top level, so
        # each must be a single expression that defines a function of the given name.
        for (cb_name, code) in callback_defs
            ex = try
                Meta.parse(string(code))
            catch e
                throw(ArgumentError("On-load callback '$(cb_name)' definition must parse as a single expression (wrap multiple statements in `begin ... end`): $(sprint(showerror, e))"))
            end
            if !defines_function(ex, Symbol(cb_name))
                throw(ArgumentError("On-load callback '$(cb_name)' definition does not define a function named '$(cb_name)'!"))
            end
        end

        if init_def !== nothing
            check_init_def(string(init_def))
        end

        if isempty(licenses)
            throw(ArgumentError("Must provide at least one license for JLLBuild!"))
        end

        return new(
            string(src_version),
            platform,
            string(name),
            artifact,
            Dict{String,JLLArtifactBinding}(String(name) => art for (name, art) in auxiliary_artifacts),
            empty_convert(AbstractJLLProduct, products),
            empty_convert(JLLPackageDependency, deps),
            empty_convert(JLLSourceRecord, sources),
            licenses,
            lazy,
            Dict{Symbol,String}(Symbol(k) => string(v) for (k,v) in callback_defs),
            init_def === nothing ? nothing : string(init_def),
        )
    end
end

function JLLBuildInfo(;src_version, platform, name,
                          artifact = JuliaBundledPath("private_shlibdir"), products, licenses,
                          deps = [], sources = [], lazy = false, callback_defs = Dict(),
                          init_def = nothing, auxiliary_artifacts = Dict())
    return JLLBuildInfo(src_version, platform, name, artifact, auxiliary_artifacts,
                           products, deps, sources, licenses, lazy, callback_defs, init_def)
end

function generate_toml_dict(info::JLLBuildInfo)
    d = Dict(
        "artifact" => generate_toml_dict(info.artifact),
        "src_version" => info.src_version,
        "deps" => generate_toml_dict.(info.deps),
        "sources" => generate_toml_dict.(info.sources),
        "licenses" => generate_toml_dict.(info.licenses),
        "platform" => triplet(info.platform),
        "name" => string(info.name),
        "auxilliary_artifacts" => Dict(string(name) => generate_toml_dict(art) for (name, art) in info.auxiliary_artifacts),
        "lazy" => string(info.lazy),
        "callback_defs" => Dict(string(k) => v for (k, v) in info.callback_defs),
        "products" => generate_toml_dict.(info.products),
    )
    if info.init_def !== nothing
        d["init_def"] = info.init_def
    end
    return d
end

function parse_toml_dict(::Type{JLLBuildInfo}, d::Dict)
    return JLLBuildInfo(;
        src_version = d["src_version"],
        deps = [parse_toml_dict(JLLPackageDependency, p) for p in d["deps"]],
        sources = [parse_toml_dict(JLLSourceRecord, p) for p in d["sources"]],
        licenses = parse_toml_dict.(JLLBuildLicense, d["licenses"]),
        platform = parse(AbstractPlatform, d["platform"]),
        name = d["name"],
        artifact = parse_artifact_dict(d["artifact"]),
        auxiliary_artifacts = Dict(name => parse_toml_dict(JLLArtifactBinding, art) for (name, art) in d["auxilliary_artifacts"]),
        lazy = parse(Bool, d["lazy"]),
        callback_defs = Dict{Symbol,String}(Symbol(k) => string(v) for (k,v) in d["callback_defs"]),
        init_def = get(d, "init_def", nothing),
        products = [parse_toml_dict(AbstractJLLProduct, p) for p in d["products"]],
    )
end

function guess_julia_compat(artifacts)
    julia_v16_platforms = [
        Platform("aarch64", "macos"),
        Platform("armv6l", "linux"; libc="glibc"),
        Platform("armv6l", "linux"; libc="musl"),
    ]
    for artifact in artifacts
        # If any of our artifacts contain one of these platforms, we have a hard
        # dependency on Julia v1.6+
        if any(platforms_match.(Ref(artifact.platform), julia_v16_platforms))
            return "1.6"
        end
    end

    # LazyJLLWrappers needs `Pkg.Artifacts`, which arrived in Julia v1.3
    return "1.3"
end

"""
    JLLInfo

A structure representing a JLL that is to be generated.  All relevant information on the
JLL is stored within, including sources
"""
@struct_hash_equal struct JLLInfo
    # Name of the JLL, e.g. `libfoo_jll`
    name::String

    # Version of the JLL that is being published (strict SemVer adherence)
    version::VersionNumber

    # Each platform build can be completely different from the others, so all the other
    # information is stored in `builds`
    builds::Vector{JLLBuildInfo}

    # A snippet of Julia code that is used to add specific tags to the platform that will
    # be used to look up the correct artifact from `artifacts`.
    platform_augmentation_code::String

    # This JLL can declare a compatibility against Julia itself.
    # If `artifacts` contains builds for one of the platforms that requires
    # `v1.6` (such as `aarch64-apple-darwin` or `armv6l-linux-gnueabihf`) we
    # automatically default to `v1.6`, otherwise we default to `v1.3`.
    # Note that all the new LazyLibrary stuff only kicks in for Julia `v1.11+`,
    # but we still do our best to support older julia versions.
    julia_compat::String

    function JLLInfo(name, version, artifacts, platform_augmentation_code, julia_compat)
        return new(
            string(name),
            VersionNumber(version),
            artifacts,
            string(platform_augmentation_code),
            julia_compat,
        )
    end
end
function JLLInfo(;name, version, builds,
                  platform_augmentation_code = "",
                  julia_compat = guess_julia_compat(builds))
    return JLLInfo(name, version, builds, platform_augmentation_code, julia_compat)
end

function Base.BinaryPlatforms.select_platform(jll::JLLInfo, platform::AbstractPlatform = HostPlatform())
    builds = Dict(jart.platform => jart for jart in jll.builds)
    jart = Base.BinaryPlatforms.select_platform(builds, platform)
    if jart === nothing
        throw(ArgumentError("No matching platform for $(platform) found in $(jll.builds)"))
    end
    return jart
end

# For historical reasons, our UUIDs are generated with some rather strange constants
function jll_specific_uuid5(namespace::UUID, key::String)
    data = [reinterpret(UInt8, [namespace.value]); codeunits(key)]
    u = reinterpret(UInt128, SHA.sha1(data)[1:16])[1]
    u &= 0xffffffffffff0fff3fffffffffffffff
    u |= 0x00000000000050008000000000000000
    return UUID(u)
end
const uuid_package = UUID("cfb74b52-ec16-5bb7-a574-95d9e393895e")
# For even more interesting historical reasons, we append an extra
# "_jll" to the name of the new package before computing its UUID.
UUID(info::JLLInfo) = jll_specific_uuid5(uuid_package, "$(info.name)_jll_jll")


function generate_toml_dict(info::JLLInfo)
    return Dict(
        "format_version" => "1.0",
        "name" => info.name,
        "version" => string(info.version),
        "builds" => generate_toml_dict.(info.builds),
        "julia_compat" => info.julia_compat,
        "platform_augmentation_code" => info.platform_augmentation_code,
    )
end

function parse_toml_dict(::Type{JLLInfo}, d::Dict)
    check_format_version(d)
    return JLLInfo(;
        name = d["name"],
        version = VersionNumber(d["version"]),
        builds = [parse_toml_dict(JLLBuildInfo, p) for p in d["builds"]],
        platform_augmentation_code = d["platform_augmentation_code"],
        julia_compat = d["julia_compat"],
    )
end

function check_format_version(jll)
    if !haskey(jll, "format_version")
        return v"1.0.0"
    end
    format = tryparse(VersionNumber, string(jll["format_version"]))
    if format === nothing
        throw(ArgumentError("invalid `format_version`"))
    end
    if format.major != 1
        throw(ArgumentError("unsupported `format_version` v$(format.major); expected v1"))
    end
    return format
end

parse_toml_dict(d::Dict) = parse_toml_dict(JLLInfo, d)

function bind_jll_artifact!(artifacts_toml_path::String, name::String, platform::AbstractPlatform,
                            artifact::JLLArtifactBinding; lazy::Bool = false)
    kwargs = Dict(
        :download_info => [(s.url, bytes2hex(s.tarball_hash)) for s in artifact.download_sources],
        :lazy => lazy,
        :force => true,
    )

    if !isa(platform, AnyPlatform)
        kwargs[:platform] = platform
    end

    Pkg.Artifacts.bind_artifact!(
        artifacts_toml_path,
        name,
        Base.SHA1(artifact.treehash);
        kwargs...,
    )
end

function coalesce_licenses(info::JLLInfo)
    # Easy case; are all license vectors the same?
    if all(build.licenses == info.builds[1].licenses for build in info.builds)
        return Dict(l.filename => l for l in info.builds[1].licenses)
    end

    # Hard case; write out a triplet-suffixed license:
    ret = Dict{String,JLLBuildLicense}()
    for build in info.builds
        for lic in build.licenses
            ret["$(triplet(build.platform))-$(lic.filename)"] = lic
        end
    end
    return ret
end

"""
    exported_names(p::AbstractJLLProduct)

All names a JLL exports for the product `p`: its `varname` and any aliases.
"""
exported_names(p::AbstractJLLProduct) = Symbol[p.varname; exported_aliases(p)]
exported_aliases(p::AbstractJLLProduct) = hasfield(typeof(p), :aliases) ? p.aliases : Symbol[]

# The `LazyJLLWrappers` every generated JLL requires: always the latest release, so
# every JLL can use every feature a `JLL.toml` may record.
const lazy_jll_wrappers_compat = "1.2.7"

"""
    generate_pkg_hooks(out_dir::String, info::JLLInfo)

Write `.pkg/platform_augmentation.jl` (the JLL's `platform_augmentation_code`) and
`.pkg/select_artifacts.jl` into the JLL at `out_dir`.  When a package contains
`.pkg/select_artifacts.jl`, Pkg runs it in a separate process (with the target triplet
as its first argument) to decide which artifacts to install, instead of matching the
`Artifacts.toml` against the plain host platform.  The script augments the platform the
same way `LazyJLLWrappers` does when the JLL is loaded, so that the artifact the JLL
loads is the one that was installed.  As the JLL's dependencies are not loadable from
this process, the augmentation code may use only `Base` and the standard libraries.
"""
function generate_pkg_hooks(out_dir::String, info::JLLInfo)
    pkg_dir = joinpath(out_dir, ".pkg")
    mkpath(pkg_dir)
    open(joinpath(pkg_dir, "platform_augmentation.jl"); write=true) do io
        println(io, "using Base.BinaryPlatforms")
        println(io, info.platform_augmentation_code)
    end
    open(joinpath(pkg_dir, "select_artifacts.jl"); write=true) do io
        print(io, """
        # Pkg runs this with the `LOAD_PATH` of the process installing the JLL, which may
        # not include the standard libraries (e.g. within `Pkg.test()`).
        push!(Base.LOAD_PATH, dirname(@__DIR__), "@stdlib")

        using TOML, Artifacts, Base.BinaryPlatforms

        # Julia before v1.10 cannot parse riscv64 triplets, which Pkg passes when
        # installing for a riscv64 platform.
        if !haskey(BinaryPlatforms.arch_mapping, "riscv64")
            BinaryPlatforms.arch_mapping["riscv64"] = "(rv64|riscv64)"
        end

        include("./platform_augmentation.jl")
        artifacts_toml = joinpath(dirname(@__DIR__), "Artifacts.toml")

        # Get the target triplet from ARGS, if given (defaulting to the host triplet otherwise)
        target_triplet = get(ARGS, 1, Base.BinaryPlatforms.host_triplet())

        # Augment this platform object with any special tags we require
        platform = augment_platform!(HostPlatform(parse(Platform, target_triplet)))

        # Select all downloadable artifacts that match that platform
        artifacts = select_downloadable_artifacts(artifacts_toml; platform, include_lazy=false)

        # Output the result to `stdout` as a TOML dictionary
        TOML.print(stdout, artifacts)
        """)
    end
end

function generate_jll(out_dir::String, info::JLLInfo; clear::Bool = true, build_metadata::Dict{String,String} = Dict{String,String}())
    if clear && isdir(out_dir)
        for child in readdir(out_dir)
            # Don't clear `.git` directories
            if child == ".git"
                continue
            end
            rm(joinpath(out_dir, child); force=true, recursive=true)
        end
    end
    mkpath(joinpath(out_dir, "src"))

    # Generate `jll.toml`, which contains _all_ information about this JLL
    toml_dict = generate_toml_dict(info)
    open(joinpath(out_dir, "JLL.toml"); write=true) do io
        TOML.print(io, toml_dict)
    end

    # Generate the `.pkg/` hooks that let Pkg install the artifacts that match the augmented platform
    if !isempty(info.platform_augmentation_code)
        generate_pkg_hooks(out_dir, info)
    end

    # Generate `Artifacts.toml`
    artifacts_toml_path = joinpath(out_dir, "Artifacts.toml")

    # Sort builds to make this more deterministic
    for build in sort(info.builds; by=b->triplet(b.platform))
        if !isa(build.artifact, JLLArtifactBinding)
            throw(ArgumentError("Cannot generate a JLL for build '$(build.name)', whose products are bundled with Julia at '$(build.artifact.bundled_path)' rather than bound to an artifact!"))
        end

        # Bind the main artifact
        bind_jll_artifact!(artifacts_toml_path, build.name, build.platform, build.artifact; lazy=build.lazy)

        # Also bind any auxiliary artifacts (which are automatically lazy)
        for (name, binding) in build.auxiliary_artifacts
            bind_jll_artifact!(
                artifacts_toml_path,
                string(build.name, "-", name),
                build.platform,
                binding;
                lazy=true,
            )
        end
    end

    # Generate `README.md`
    open(joinpath(out_dir, "README.md"); write=true) do io
        # Start with the name of the JLL
        println(io, """
        # $(info.name) v$(info.version)
        This is an autogenerated package constructed using [JLLGenerator.jl](https://github.com/JuliaPackaging/BinaryBuilder2.jl/tree/main/JLLGenerator.jl).
        """)

        # Print provenance information
        provenance_str = ""
        if haskey(build_metadata, "build_script_url")
            build_script_url = build_metadata["build_script_url"]
            println(io, "This package was built according to [the instructions in this build script]($(build_script_url)).")

            # Parse out org/repo and point users to the appropriate bug tracker
            m = match(r"https://github.com/(?<org>[^/]+)/(?<repo>[^/]+)/.*", build_script_url)
            if m !== nothing
                println(io, """
                # Bug Reports
                If you have any issues, please report them to the [$(m[:repo]) bug tracker](https://github.com/$(m[:org])/$(m[:repo])/issues).
                """)
            end
        end

        println(io, """
        # Documentation
        For more details about JLL packages and how to use them, see the `BinaryBuilder.jl` [documentation](https://docs.binarybuilder.org/stable/jll/).
        """)
    
        source_versions = unique([jart.src_version for jart in info.builds])
        source_versions_str = length(source_versions) == 1 ?
                          "version v$(only(source_versions))" :
                          "versions $(string(source_versions))"

        println(io, """
        # Sources
        The binaries for `$(info.name)` have been built from upstream sources $(source_versions_str):
        """)

        sources = unique(stack([jart.sources for jart in info.builds]))
        for source in sources
            println(io, " - [$(source.url)]($(source.url)) (treehash: $(source.treehash))")
        end

        println(io, """
        # Platforms

        `$(info.name)` is available for the following platforms:
        """)
        for jart in info.builds
            println(io, " - `$(jart.platform)`")
        end

        # In general, we'd need access to a registry lookup to turn our name/UUID pairs in `JLLInfo`
        # into a linkable URL, so we punt this off to the caller by only printing the name unless
        # the URL is listed in `dep_url_mapping` in the `build_metadata` dictionary.
        deps = unique(vcat([jart.deps for jart in info.builds]...))
        dep_url_mapping = get(build_metadata, "dep_url_mapping", Dict{String,String}())
        println(io, """
        # Dependencies
        The following JLL packages are required by `$(info.name)`:
        """)
        for dep in deps
            dep_url = get(dep_url_mapping, dep.name, nothing)
            if dep_url !== nothing
                println(io, " - [`$(dep.name)`]($(dep_url))")
            else
                println(io, " - `$(dep.name)`")
            end
        end

        println(io, """
        # Products
        
        The code bindings within this package are generated to wrap the following `Product`s:
        <TODO>
        """)        
    end

    # Generate top-level `LICENSE.md` (always MIT)
    open(joinpath(out_dir, "LICENSE.md"); write=true) do io
        println(io, get_license_text("MIT"))
    end

    # Generate per-build licenses
    mkpath(joinpath(out_dir, "licenses"))
    for (name, lic) in coalesce_licenses(info)
        open(joinpath(out_dir, "licenses", name); write=true) do io
            println(io, lic.license_text)
        end
    end

    # Generate `Project.toml`
    open(joinpath(out_dir, "Project.toml"); write=true) do io
        project_dict = Dict(
            "name" => "$(info.name)_jll",
            "uuid" => string(UUID(info)),
            "version" => string(info.version),
            # We'll add either `Pkg` or `Artifacts` to this list, depending on the `julia_compat`.
            "deps" => Dict{String,Any}(
                "LazyJLLWrappers" => "21706172-204c-4d4f-5420-656854206f44",
                "Libdl" => "8f399da3-3557-5675-b5ff-fb832c97cbdb",
            ),

            "compat" => Dict{String,Any}(
                "LazyJLLWrappers" => lazy_jll_wrappers_compat,
                "julia" => info.julia_compat,
            )
        )

        # If our julia_compat is too old, add `Pkg` as a dependency, otherwise use `Artifacts`:
        if v"1.5" ∈ Pkg.Types.semver_spec(info.julia_compat)
            project_dict["deps"]["Pkg"] = "44cfe95a-1eb2-52ea-b672-e2afdf69b78f"
        else
            project_dict["deps"]["Artifacts"] = "56f22d72-fd6d-98f1-02f0-08ddc0907c33"
        end

        alldeps = unique(vcat((a.deps for a in info.builds)...))
        
        # Check for dependencies specified multiple times with different versions,
        # collapsing them into a single version if possible:
        alldeps_by_uuid = Dict(d.uuid => JLLPackageDependency[] for d in alldeps)
        for dep in alldeps
            if !haskey(alldeps_by_uuid, dep.uuid)
                alldeps_by_uuid[dep.uuid] = JLLPackageDependency[]
            end
            push!(alldeps_by_uuid[dep.uuid], dep)
        end
        for (uuid, deps) in alldeps_by_uuid
            if length(deps) > 1
                # Ensure that they all use the same name:
                names = unique([d.name for d in deps])
                if length(names) != 1
                    throw(ArgumentError("Cannot refer to the same dependency '$(uuid)' by different names: $(repr(names))"))
                end
                name = only(names)

                version_specs = compat_spec.([d.compat for d in deps])
                final_compat = intersect(version_specs...)
                if isempty(final_compat)
                    throw(ArgumentError("Unable to satisfy multiple compat constraints on dependency '$(name) ($(uuid))': $(join(repr.(unique([d.compat for d in deps])), ", "))"))
                end

                # Replace all those deps by a single dep with the given restricted compat:
                alldeps_by_uuid[uuid] = [JLLPackageDependency(
                    name,
                    uuid,
                    workaround_string(final_compat),
                )]
            end
        end

        alldeps = only.(values(alldeps_by_uuid))
        for dep in alldeps
            name = string(dep.name)
            project_dict["deps"][name] = string(dep.uuid)
            if compat_spec(dep.compat) != Pkg.Types.VersionSpec("*")
                project_dict["compat"][name] = dep.compat
            end
        end
        TOML.print(io, project_dict)
    end

    # Generate JLLWrapper stub
    open(joinpath(out_dir, "src", "$(info.name)_jll.jl"); write=true) do io
        println(io, """
        module $(info.name)_jll
        using LazyJLLWrappers
        @generate_jll_from_toml()
        end # module $(info.name)_jll
        """)
    end
end

# BB-specific stuff (like version of BB used to do build, etc... will be in a separate `BB.toml`)
@warn("""
TODO: Add the following to our JLL.toml output:
- Upstream URL
- Description
""")

# This function will be overloaded by `BinaryBuilderProductsExt`
function AbstractProducts(infos, platform)
    error("Must load BinaryBuilderProducts to reconstruct products from JLLInfos!")
end

end # module JLLGenerator
