"""
    get_augmented_platform(jll_dict)

Check for a `platform_augmentation` key in `jll_dict`, and if it exists, evaluate it
in an anonymous module.  The code should define an `augment_platform!(p::Platform)`
method as described in the Pkg docs [0].

[0] https://pkgdocs.julialang.org/v1/artifacts/#Extending-Platform-Selection
"""
function get_augmented_platform(jb, jll)
    # If there is no `platform_augmentation_code` key, don't do anything,
    # we just always use `HostPlatform()`.
    platform_augmentation_code = get(jll, "platform_augmentation_code", "")
    if isempty(platform_augmentation_code)
        return HostPlatform()
    end

    # Otherwise, let's parse the platform augmentation code and evaluate it
    # within `jb.module`.  We place the platform augmentation code within
    # its own module so that it cannot conflict with our other code.
    # We evaluate it immediately (rather than add it to `jb.top_level_blocks`)
    # because we need to get the value of `platform` right now.  Initially,
    # I had intended to evaluate it now and also add it to `jb.top_level_blocks`
    # for greater consistency, but I can't figure out how to evaluate ephemeral
    # chunks of code during precompilation of a module, all evaluated code
    # appears to need to belong to the module under compilation, and I don't
    # want to store our platform augmentation code twice.
    platform_augmentation_module = Core.eval(jb.mod, :(
        module platform_augmentation_module
            using LazyJLLWrappers.BinaryPlatforms
            $(Meta.parse(platform_augmentation_code))
        end # module
    ))
    # The module was defined in a newer world than this function runs in, so its
    # bindings must be accessed through `invokelatest()`.
    if !Base.invokelatest(isdefined, platform_augmentation_module, :augment_platform!)
        throw(ArgumentError("`platform_augmentation` code does not contain definition for `augment_platform!()`:\n$(platform_augmentation_code)\n"))
    end
    augment_platform! = Base.invokelatest(getproperty, platform_augmentation_module, :augment_platform!)
    platform = Base.invokelatest(augment_platform!, HostPlatform())

    # Verify that the result of running `platform_augmentation_module.augment_platform!()`
    # at runtime matches what we ran at compile-time.
    push!(jb.init_blocks, quote
        host_platform = platform_augmentation_module.augment_platform!(LazyJLLWrappers.HostPlatform())
        if $(platform) != host_platform
            # TODO: Ask Jameson for a `__verify__()` or similar, so that we can abort
            # loading of this module and compile a new one, rather than just erroring
            # out within `__init__()`.
            error(string("Cached host platform ", $(platform), " != live host platform ", host_platform))
        end
    end)

    return platform
end

"""
    select_artifact(artifacts::Vector, host::AbstractPlatform)

Select a single artifact from our set of artifacts by first determining the name
of the artifact that should be used (overrideable by a preference)
"""
function select_artifact(artifacts, name::String, host::AbstractPlatform)
    # The `artifacts` vector contains metadata about potentially multiple disparate names,
    # e.g. `XZ` vs. `XZ_logs`, vs `XZ-debug`, etc... We first select based on the given
    # `name`, and then select based on the `host` platform.
    artifacts = filter(a -> a["name"] == name, artifacts)
    if isempty(artifacts)
        throw(ArgumentError("No artifacts found matching name '$(name)', this JLL is malformed."))
    end

    if any(a["platform"] == "any" for a in artifacts)
        if length(artifacts) == 1
            return artifacts[1]
        end
        # Throw an error since `AnyPlatform` artifacts can't exist alongside any other artifact with the same name.
        throw(ArgumentError("AnyPlatform artifact $(name) must be a singleton, this JLL is malformed."))
    end

    # Otherwise, do platform selection.  Builds whose platform triplet this Julia
    # cannot parse (e.g. `riscv64` before Julia v1.10) can never match the host,
    # so they are dropped rather than causing an error.
    parsed = Dict{Platform,Any}()
    for a in artifacts
        p = tryparse(Platform, a["platform"])
        if p !== nothing
            parsed[p] = a
        end
    end
    return select_platform(parsed, host)
end

function dead_jll_definition(jb::JLLBlocks)
    push!(jb.top_level_blocks, :(is_available() = false))
    push!(jb.top_level_blocks, :(eager_mode() = nothing))
    declare_path_libpath(jb)

    # As with `JLLWrappers`, a JLL with no build for this platform declares
    # `artifact_dir` (where the language allows it) but never assigns it.
    if VERSION >= v"1.9"
        push!(jb.top_level_blocks, :(global artifact_dir::String))
    end
end

"""
    artifact_treehash(build)

Return the `Base.SHA1` tree hash of `build`'s artifact.  The hashes in a `JLL.toml`
are `MultiHashParsing` hashes, of which only `sha1` ones are supported.
"""
function artifact_treehash(build)
    treehash = build["artifact"]["treehash"]
    if !startswith(treehash, "sha1:")
        throw(ArgumentError("Treehash must start with `sha1:`: '$(treehash)'"))
    end
    return Base.SHA1(treehash[6:end])
end

"""
    declare_artifact_dir(jb, build)

Define `find_artifact_dir()`, which returns the directory of the selected artifact,
and the `artifact_dir::String` global that `__init__()` sets to its result before
any product paths or the JLL's own `init_def` code are computed, as `JLLWrappers` does.
The directory is located with `artifact_path()`, which honors `Overrides.toml`, the
same way the product paths are; it is not downloaded if it is missing.
"""
function declare_artifact_dir(jb::JLLBlocks, build)
    treehash = artifact_treehash(build)
    push!(jb.top_level_blocks, :(find_artifact_dir() = artifact_path($(treehash))))
    push!(jb.top_level_blocks, emit_typed_global(:artifact_dir, String, ""; isconst=false))
    push!(jb.init_blocks, :(global artifact_dir = find_artifact_dir()))
end

function declare_path_libpath(jb::JLLBlocks)
    push!(jb.top_level_blocks, emit_typed_global(:PATH, Ref{String}, Ref{String}(""); isconst=true))
    push!(jb.top_level_blocks, emit_typed_global(:LIBPATH, Ref{String}, Ref{String}(""); isconst=true))
    push!(jb.top_level_blocks, emit_typed_global(:PATH_list, Vector{String}, String[]; isconst=true))
    push!(jb.top_level_blocks, emit_typed_global(:LIBPATH_list, Vector{String}, String[]; isconst=true))
end


function top_level_statements(jb::JLLBlocks, artifact, platform)
    # `Artifacts` and `BinaryPlatforms` come from `Pkg` before Julia v1.6 and from
    # their own stdlibs afterwards, and a JLL declares only one of `Pkg` or `Artifacts`
    # as a dependency, so reach both through `LazyJLLWrappers` rather than importing them.
    push!(jb.top_level_blocks, :(using Libdl, LazyJLLWrappers))
    push!(jb.top_level_blocks, :(using LazyJLLWrappers: artifact_path))
    push!(jb.top_level_blocks, :(using LazyJLLWrappers.BinaryPlatforms))

    # Add `using $dep` for every dep
    for dep in artifact["deps"]
        push!(jb.top_level_blocks, :(using $(Symbol(dep["name"]))))
    end

    # Add `is_available()` definition (this is false in `dead_jll_definition()`)
    push!(jb.top_level_blocks, :(is_available() = true))

    # Add callback function definitions.  Even if we're not using `LazyLibrary` objects
    # that are actually capable of calling callback functions, we call these in `__init__()`.
    append!(jb.top_level_blocks, Meta.parse.(values(artifact["callback_defs"])))

    # Also add `PATH` and `LIBPATH` initialization
    declare_path_libpath(jb)

    # Add our platform object, so that we can introspect the result of platform augmentation
    push!(jb.top_level_blocks, emit_typed_global(:platform, typeof(platform), Meta.parse(repr(platform)); isconst=true))

    declare_artifact_dir(jb, artifact)
end

"""
    build_eager_mode(jb, lib_products)

In order to be compatible with JLLWrappers (the old version) we need to
support a way to force all libraries to load eagerly so that downstream
JLLs are able to make use of our libraries.  This method will define an
`eager_mode()` function that ensures that all libraries in this JLL are
dlopen()'ed and ready for use.  Old JLLWrappers will then call
`eager_mode()` on all dependencies to ensure that they are available.
"""
function build_eager_mode(jb::JLLBlocks, lib_products)
    statements = Expr[]
    # For every library in `lib_products`, open it!  A `LazyLibrary` is opened
    # through the object itself, so that its dependencies and on-load callback run.
    for lib in lib_products
        var_name, path_var_name, _ = product_names(lib)
        push!(statements, :(dlopen($(use_lazy_libraries() ? var_name : :(LazyJLLWrappers.dlopen_path($(path_var_name)))))))
    end

    push!(jb.top_level_blocks, quote
        function eager_mode()
            $(statements...)
        end
    end)
end


function emit_typed_global(name, type, val; isconst::Bool = false)
    # On Julia v1.9+ we can type-annotate global variables, which provides slightly
    # better performance when grabbing these values.
    local ret
    if VERSION >= v"1.9"
        ret = quote
            $(name)::$(type) = $(val)
        end
    else
        ret = quote
            $(name) = $(val)
        end
    end

    if isconst
        ret = Expr(:const, Base.remove_linenums!(ret).args...)
    end
    return ret
end

function product_names(product)
    var_name = Symbol(product["name"])
    path_var_name = Symbol(string(product["name"], "_path"))
    lazy_path_var_name = Symbol(string("_", product["name"], "_path"))
    return var_name, path_var_name, lazy_path_var_name
end

use_lazy_libraries() = isdefined(Libdl, :LazyLibrary)

"""
    alias_definitions(define, jb, product, path_var_name)

Export each of `product`'s aliases (further names for it, as a symlink is for a file):
`define(alias)` binds `alias` to the same object as the product, and `<alias>_path`
is set to the product's path, so that a preference overriding the product's path
applies to its aliases as well.
"""
function alias_definitions(define, jb::JLLBlocks, product, path_var_name::Symbol)
    for alias in Symbol.(get(product, "aliases", String[]))
        define(alias)
        alias_path_var_name = Symbol(string(alias, "_path"))
        push!(jb.top_level_blocks, emit_typed_global(alias_path_var_name, String, ""; isconst=false))
        push!(jb.init_blocks, :(global $(alias_path_var_name) = $(path_var_name)))
        push!(jb.exports, alias)
    end
end

function gen_lazy_artifact_path(jb::JLLBlocks, build, product)
    treehash = artifact_treehash(build)
    var_name, path_var_name, lazy_path_var_name = product_names(product)

    if !use_lazy_libraries()
        # Fully-eager regime: no lazy path object at all.  Every path variable
        # is a plain `String`, resolved in `__init__()`.
        path_expr = :(joinpath(artifact_path($(treehash)), $(product["path"])))
        if VERSION >= v"1.6.0"
            # An overriding preference substitutes the path outright
            path_expr = load_preference(jb.mod, string(path_var_name), path_expr)
        end
        push!(jb.top_level_blocks, emit_typed_global(path_var_name, String, ""; isconst=false))
        push!(jb.init_blocks, :(global $(path_var_name) = $(path_expr)))

        # There is no lazy path object in this regime.
        return var_name, path_var_name, nothing
    end

    lazy_artifact_path = quote
        Libdl.LazyLibraryPath(
            LazyArtifactDir($(treehash)),
            $(product["path"]),
        )
    end

    # If we're on a new enough Julia, check for an overriding preference
    if VERSION >= v"1.6.0"
        # This is some crazy dynamism; if we have a preference set, we
        # return a String pointing to the object, otherwise we return an `Expr`
        # that defines the `Libdl.LazyLibraryPath`, both of which can be interpolated
        # `jb.top_level_blocks` just fine.
        lazy_artifact_path = load_preference(
            jb.mod,
            string(path_var_name),
            lazy_artifact_path,
        )
    end
    push!(jb.top_level_blocks, :(const $(lazy_path_var_name) = $(lazy_artifact_path)))

    # This value is kept a `String` for backwards-compatibility purposes, it is filled out in `__init__()`.
    push!(jb.top_level_blocks, emit_typed_global(path_var_name, String, ""; isconst=false))

    # I wish we didn't have to do this, but there's likely a lot of code out there that depends on
    # `Foo_jll.libfoo_path` being a String.
    push!(jb.init_blocks, :(global $(path_var_name) = string($(lazy_path_var_name))::String))

    return var_name, path_var_name, lazy_path_var_name
end

function init_footer(jb::JLLBlocks, build, lib_products)
    for product in build["products"]
        if product["type"] == "executable"
            _, path_var_name, _ = product_names(product)
            push!(jb.init_blocks, :(push!(PATH_list, dirname($(path_var_name)))))
        end
    end
    for lib in lib_products
        _, path_var_name, _ = product_names(lib)
        push!(jb.init_blocks, :(push!(LIBPATH_list, dirname($(path_var_name)))))
    end

    # Append our dependencies' PATH and LIBPATH:
    for dep in build["deps"]
        push!(jb.init_blocks, quote
            append!(PATH_list, $(Symbol(dep["name"])).PATH_list)
            append!(LIBPATH_list, $(Symbol(dep["name"])).LIBPATH_list)
        end)
    end

    # Unique the lists, and assign them to our globals:
    push!(jb.init_blocks, quote
        unique!(PATH_list)
        unique!(LIBPATH_list)
        PATH[] = join(PATH_list, $(pathsep))
        LIBPATH[] = join(vcat(LIBPATH_list, Base.invokelatest(LazyJLLWrappers.get_julia_libpaths))::Vector{String}, $(pathsep))
    end)

    # The JLL's own `init_def` code runs last, as a `JLLWrappers` `init_block` does,
    # so that it can use `artifact_dir`, the product paths, `PATH` and `LIBPATH`.
    init_def = get(build, "init_def", nothing)
    if init_def !== nothing
        push!(jb.init_blocks, parse_init_def(init_def))
    end
end

"""
    parse_init_def(code::AbstractString)

Parse a JLL's `init_def`, which may hold any number of statements, into a single block.
"""
function parse_init_def(code::AbstractString)
    return Meta.parse(string("begin\n", code, "\nend"))
end
