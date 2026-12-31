using BinaryBuilderToolchains: gcc_platform

"""
    BuildTargetSpec

BinaryBuilder2 supports an extremely flexible (and thereby annoyingly
complicated) way of specifying what toolchains to place where within the build
environment.  Read the [`BuildTargetSpec`](@ref) documentation page for the
full details.
"""
struct BuildTargetSpec
    name::String
    platform::CrossPlatform
    toolchains::Vector{AbstractToolchain}
    dependencies::Vector{AbstractSource}
    build_time_dependencies::Vector{AbstractSource}

    # Flags can be one of:
    #  `:native`  -- this is a toolchain for the build machine itself
    #  `:default` -- this is the "default" toolchain, and should be invokable by `cc`, etc...
    flags::Set{Symbol}

    function BuildTargetSpec(name::AbstractString,
                            platform::CrossPlatform,
                            toolchains::Vector,
                            dependencies::Vector,
                            build_time_dependencies::Vector,
                            flags::Union{Vector,Set})
        name = String(name)
        flags = Set{Symbol}(flags)
        toolchains = Vector{ConvenienceToolchain}(toolchains)
        dependencies = Vector{ConvenienceSource}(dependencies)
        build_time_dependencies = Vector{ConvenienceSource}(build_time_dependencies)

        # Concretize dependencies for `platform`
        dependencies = apply_platform.(dependencies, (platform.target,))
        build_time_dependencies = apply_platform.(build_time_dependencies, (platform.target,))

        # Concretize toolchains for `platform`
        toolchains = map(toolchains) do toolchain
            # Set flags and whatnot if applicable
            toolchain = alter_toolchain(target_prefix(name, platform, flags), toolchain)

            # Alter wrapper and environment prefix mappings based on our `name`:
            toolchain = rename_wrapper_prefixes(name, flags, toolchain)
            return apply_platform(toolchain, platform)
        end

        return new(name, platform, toolchains, dependencies, build_time_dependencies, flags)
    end
end

function Base.show(io::IO, bts::BuildTargetSpec)
    print(io, "TargetSpec($(bts.name), $(string(bts.platform)), $(bts.toolchains))")
end

# This is where JLLSources get installed
function target_prefix(name::String, platform::CrossPlatform, flags::Set{Symbol})
    if :native ∈ flags
        return "/usr/local"
    else
        return string("/workspace/destdir/$(name)-$(triplet(platform.target))")
    end
end
target_prefix(bts::BuildTargetSpec) = target_prefix(bts.name, bts.platform, bts.flags)
# This is where toolchains get installed
function toolchain_prefix(bts::BuildTargetSpec, ::AbstractToolchain)
    return string("/opt/$(bts.name)-$(triplet(bts.platform.target))")
end
# The HostToolsToolchain gets put into its own place to minimize
# conflicts with bootstrap CToolchains.
toolchain_prefix(bts::BuildTargetSpec, ::HostToolsToolchain) = "/opt/$(bts.name)-tools"

function rename_wrapper_prefixes(name::String, flags::Set{Symbol}, pw::PlatformlessWrapper{T}) where T
    pw = copy(pw)
    if hasfield(T, :wrapper_prefixes) && hasfield(T, :env_prefixes)
        # wrapper_prefixes control the naming of the wrapper bash scripts for the toolchains
        wrapper_prefixes = String[]
        # env_prefixes control the naming of environment variables that point to our wrappers
        env_prefixes = String[]
        
        # if `name` is "host", this makes a "host-x86_64-linux-gnu-gcc" wrapper.
        push!(wrapper_prefixes, string(name, "-\${triplet}-"))
        push!(wrapper_prefixes, "\${triplet}-")
        # if `name` is `"host`", this makes "$HOSTCC" and "$HOST_CC" envvars
        append!(env_prefixes, [
            uppercase(name),
            string(uppercase(name), "_"),
        ])

        # If `:default` is set in our flags, make a `x86_64-linux-gnu-gcc` wrapper
        # as well as a `gcc` wrapper and point `$CC` at our compiler.
        if :default ∈ flags
            push!(wrapper_prefixes, "")
            push!(env_prefixes, "")
        end
        pw.kwargs[:wrapper_prefixes] = wrapper_prefixes
        pw.kwargs[:env_prefixes] = env_prefixes
    end
    return pw
end

function alter_toolchain(target_prefix::String, pw::PlatformlessWrapper{CToolchain})
    # Alter this object to contain extra flags, prefixes, etc...
    pw = copy(pw)

    # Add the install prefix's include and library directories.  Use `-isystem`,
    # so that the build's own `-I` flags take precedence.
    pw.kwargs[:extra_cflags] = String[
        get(pw.kwargs, :extra_cflags, String[])...,
        "-isystem", "$(target_prefix)/include",
    ]
    pw.kwargs[:extra_libdirs] = String[
        get(pw.kwargs, :extra_libdirs, String[])...,
        "$(target_prefix)/lib",
    ]
    return pw
end
function alter_toolchain(target_prefix::String, pw::PlatformlessWrapper{CMakeToolchain})
    pw = copy(pw)

    # Search the install prefix for dependencies.
    pw.kwargs[:prefix_paths] = String[
        get(pw.kwargs, :prefix_paths, String[])...,
        target_prefix,
    ]
    # CMake searches `/usr/local` by default on all Unix-like platforms, whether
    # cross-compiling or not, but in our build environment that is the host prefix,
    # holding dependencies built for the host.  Only the host toolchain may look there.
    if target_prefix != host_prefix()
        pw.kwargs[:ignore_prefix_paths] = String[
            get(pw.kwargs, :ignore_prefix_paths, String[])...,
            host_prefix(),
        ]
    end
    return pw
end
alter_toolchain(::String, pw::PlatformlessWrapper) = pw
alter_toolchain(::String, toolchain::AbstractToolchain) = toolchain

# Each toolchain target gets its own directory-like environment variables
function add_target_dir_envs(env, target_prefix_path, platform, name)
    # If `name` is `""`, we want to export things like `${prefix}`.
    # If `name` is `"target"`, we want to export things like `${target_prefix}`.
    function name_maker(name, attribute)
        if isempty(name)
            return attribute
        else
            return string(name, "_", attribute)
        end
    end

    target_envs = Dict(
        name_maker(name, "prefix") => target_prefix_path,
        name_maker(name, "bindir") => "$(target_prefix_path)/bin",
        name_maker(name, "libdir") => "$(target_prefix_path)/lib",
        name_maker(name, "shlibdir") => Sys.iswindows(platform) ? "$(target_prefix_path)/bin" : "$(target_prefix_path)/lib",
        name_maker(name, "includedir") => "$(target_prefix_path)/include",
        name_maker(name, "dlext") => dlext(platform)[2:end],
        name_maker(name, "nbits") => string(nbits(platform)),
    )

    # If `name` is empty (denoting the "default" target) we rename these
    # environment variables a bit so that we don't have empty strings here.
    if !isempty(name)
        target_envs[name] = "$(triplet(gcc_platform(platform)))"
        target_envs["bb_full_$(name)"] = "$(triplet(platform))"
    else
        target_envs["bb_default_target"] = "$(triplet(gcc_platform(platform)))"
        target_envs["bb_full_default_target"] = "$(triplet(platform))"
    end
    return path_appending_merge(env, target_envs)
end

function apply_toolchains(bts::BuildTargetSpec,
                          env::Dict{String,String},
                          source_trees::Dict{String,Vector{AbstractSource}})
    # Set target dir envs such as `${target_prefix}`
    env = add_target_dir_envs(env, target_prefix(bts), bts.platform.target, bts.name)
    if :default ∈ bts.flags
        # If we're the default, also set `${prefix}`
        env = add_target_dir_envs(env, target_prefix(bts), bts.platform.target, "")
    end

    for toolchain in bts.toolchains
        # Add toolchain environment variables
        tc_prefix = toolchain_prefix(bts, toolchain)
        env = path_appending_merge(env, toolchain_env(toolchain, tc_prefix; build_sandbox_prefix=tc_prefix))

        # Add the source trees for these toolchains
        if !haskey(source_trees, tc_prefix)
            source_trees[tc_prefix] = AbstractSource[]
        end
        append!(source_trees[tc_prefix], toolchain_sources(toolchain; build_sandbox_prefix=tc_prefix))
    end

    return env, source_trees
end

function get_default_target_spec(specs::Vector{BuildTargetSpec})
    idx = findfirst(bts -> :default ∈ bts.flags, specs)
    if idx === nothing
        return nothing
    end
    return specs[idx]
end
function get_host_target_spec(specs::Vector{BuildTargetSpec})
    idx = findfirst(bts -> :native ∈ bts.flags, specs)
    if idx === nothing
        return nothing
    end
    return specs[idx]
end
function get_target_spec_by_name(specs::Vector{BuildTargetSpec}, name::String)
    idx = findfirst(bts -> name == bts.name, specs)
    if idx === nothing
        return nothing
    end
    return specs[idx]
end


# PlatformlessWrapper support
function BuildTargetSpec(name::String,
                         toolchains::Vector,
                         dependencies::Vector,
                         build_time_dependencies::Vector,
                         flags::Set{Symbol})
    toolchains = Vector{PlatformlessWrapper{<:AbstractToolchain}}(toolchains)
    dependencies = Vector{ConvenienceSource}(dependencies)
    build_time_dependencies = Vector{ConvenienceSource}(build_time_dependencies)
    return PlatformlessWrapper{BuildTargetSpec}(;
        args = [name, toolchains, dependencies, build_time_dependencies, flags],
    )
end

function apply_platform(pw::PlatformlessWrapper{BuildTargetSpec}, platform::CrossPlatform)
    name, toolchains, dependencies, build_time_dependencies, flags = pw.args
    return BuildTargetSpec(
        name,
        platform,
        toolchains,
        dependencies,
        build_time_dependencies,
        flags,
    )
end
function PlatformlessWrapper(bts::BuildTargetSpec)
    return BuildTargetSpec(
        bts.name,
        PlatformlessWrapper.(bts.toolchains),
        PlatformlessWrapper.(bts.dependencies),
        PlatformlessWrapper.(bts.build_time_dependencies),
        bts.flags,
    )
end
