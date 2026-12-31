using BinaryBuilderToolchains: with_cxx_csls
using JLLGenerator: exported_names
using ObjectFile: MachO
using ObjectFile.MachO: MachOHandle, MachOLoadCmds, MachOSymtabCmd
export audit_static_libraries

struct LinkJob
    rel_path::String
    abs_path::String
    inputs::Vector{String}
    # Where the dynamic libraries among `inputs` find their own dependencies
    search_dirs::Vector{String}
    system_deps::Vector{String}
    # The directories the link may read from, besides the toolchain's
    roots::Vector{String}
end

"""
    link_job(artifact_dir, libs, info::AuditInfo, archive::JLLStaticLibraryProduct)

The trial link of `archive`, one of `libs` in `artifact_dir`.  Each dependency is linked
as its archive if it has one (adding that archive's own dependencies), and as its dynamic
library otherwise.  Returns `(job, problems, unavailable)`, where `job` is `nothing` unless
both are empty: `problems` describes each listed library that does not exist or whose
archive is not usable (see `archive_problem()`), and `unavailable` names each JLL whose
files are not available.
"""
function link_job(artifact_dir::String, libs::Vector{<:AbstractJLLProduct}, info::AuditInfo,
                  archive::JLLStaticLibraryProduct)
    own_info = AuditDependencyInfo(libs; artifact_dir)
    inputs = String[]
    system_deps = copy(archive.system_deps)
    problems = String[]
    unavailable = String[]

    # Each dependency, with the name of the JLL that lists it (`nothing` for this one)
    queue = Tuple{Union{Nothing,Symbol},JLLLibraryDep}[(nothing, dep) for dep in archive.deps]
    seen = Set{Tuple{Union{Nothing,Symbol},Symbol}}()
    while !isempty(queue)
        lister_name, dep = popfirst!(queue)
        jll_name = dep.mod === nothing ? lister_name : dep.mod
        (jll_name, dep.varname) in seen && continue
        push!(seen, (jll_name, dep.varname))

        dep_info = jll_name === nothing ? own_info : get(info.deps, jll_name, nothing)
        if dep_info === nothing || dep_info.artifact_dir === nothing
            push!(unavailable, string(jll_name))
            continue
        end
        dynamic_idx = findfirst(l -> isa(l, JLLLibraryProduct) && dep.varname in exported_names(l), dep_info.libs)
        # An alias of the dynamic library also names its archive, unless an archive has the
        # alias as its own name
        static_idx = findfirst(l -> isa(l, JLLStaticLibraryProduct) && l.varname == dep.varname, dep_info.libs)
        if static_idx === nothing && dynamic_idx !== nothing
            canonical = dep_info.libs[dynamic_idx].varname
            static_idx = findfirst(l -> isa(l, JLLStaticLibraryProduct) && l.varname == canonical, dep_info.libs)
        end
        jll_desc = jll_name === nothing ? "this JLL" : "'$(jll_name)'"
        if static_idx !== nothing
            lib = dep_info.libs[static_idx]
            problem = archive_problem(joinpath(dep_info.artifact_dir, lib.path))
            if problem !== nothing
                push!(problems, "'$(lib.varname)' of $(jll_desc): $(problem)")
                continue
            end
            push!(inputs, joinpath(dep_info.artifact_dir, lib.path))
            append!(system_deps, lib.system_deps)
            append!(queue, [(jll_name, d) for d in lib.deps])
        elseif dynamic_idx !== nothing
            push!(inputs, joinpath(dep_info.artifact_dir, dep_info.libs[dynamic_idx].path))
        else
            push!(problems, "'$(dep.varname)' of $(jll_desc): No such library")
        end
    end
    if !isempty(problems) || !isempty(unavailable)
        return nothing, unique(problems), sort(unique(unavailable))
    end

    # Dynamic libraries find their own dependencies next to any library we know of
    roots = String[]
    search_dirs = String[]
    for dep_info in (own_info, values(info.deps)...)
        dep_info.artifact_dir === nothing && continue
        push!(roots, dep_info.artifact_dir)
        for lib in dep_info.libs
            if isa(lib, JLLLibraryProduct)
                push!(search_dirs, dirname(joinpath(dep_info.artifact_dir, lib.path)))
            end
        end
    end
    job = LinkJob(archive.path, joinpath(artifact_dir, archive.path), inputs,
                  unique(search_dirs), unique(system_deps), unique(roots))
    return job, String[], String[]
end

"""
    archive_problem(path::String)

Why the file at `path` is not a static archive that any linker can use, or `nothing`.
"""
function archive_problem(path::String)
    if !is_static_archive(path)
        return "Not a static archive"
    end
    open(path) do io
        ah = readmeta(io, ArchiveHandle)
        for member in ah
            if isbitcode(ah, member)
                return "Holds LLVM bitcode ('$(member.name)'), which only LLVM linkers as new as its compiler can link; build without `-flto`"
            end
            ohs = try
                readmeta(ah, member)
            catch e
                isa(e, MagicMismatch) || rethrow()
                nothing
            end
            if ohs === nothing
                import_object = try
                    readmeta(ah, member, COFFImportObject)
                catch e
                    isa(e, MagicMismatch) || rethrow()
                    nothing
                end
                if import_object !== nothing
                    return "Is an import library for '$(import_object.dll)', not a static archive"
                end
                # Not a file that we know of
                continue
            end
            for oh in ohs
                # An object without symbols may have no symbol table at all (e.g. some of Rust's)
                if isa(oh, MachOHandle) && isempty(MachO.findall(MachOLoadCmds(oh), [MachOSymtabCmd]))
                    continue
                end
                # GCC marks LTO objects that hold no machine code
                if any(sym -> symbol_name(sym) in ("__gnu_lto_slim", "___gnu_lto_slim"), Symbols(oh))
                    return "Holds GCC LTO objects without machine code ('$(member.name)'), which only GCC can link; build with `-ffat-lto-objects`"
                end
            end
        end
        return nothing
    end
end

"""
    link_args(job::LinkJob, platform, out; builtins = String[])

Compiler driver arguments to link all of `job`'s archive into the dynamic library `out`,
with nothing but the libraries `job` lists (plus the archives `builtins`, and the MinGW
runtime on Windows).  GCC's LTO plugin is not used, as other linkers have none.  The linker lists the
files that it reads in `<out>.d`, see `linked_files()`.
"""
function link_args(job::LinkJob, platform::AbstractPlatform, out::String;
                   builtins::Vector{String} = String[])
    libs = String[]
    for name in job.system_deps
        if Sys.iswindows(platform) && name in ("msvcrt", "ucrt")
            # The platform decides the C runtime, which is linked below
            continue
        elseif startswith(name, "framework:")
            append!(libs, ["-framework", name[length("framework:")+1:end]])
        else
            push!(libs, "-l$(name)")
        end
    end
    if Sys.iswindows(platform)
        # Every DLL needs the MinGW runtime, with the platform's C runtime.  Its objects may
        # need the system libraries listed too.
        crt = get(tags(platform), "libc", "msvcrt")
        libs = String["-Wl,--start-group", libs..., "-lmingw32", "-lmingwex", "-lmoldname", "-l$(crt)", "-lkernel32", "-Wl,--end-group"]
    end
    append!(libs, builtins)
    if Sys.isapple(platform)
        # Warnings are fatal, as ld64 skips members built for another architecture with one
        return String["-dynamiclib", "-nodefaultlibs", "-fno-lto", "-o", out, "-Wl,-force_load,$(job.abs_path)", job.inputs...,
                      libs..., "-Wl,-undefined,error", "-Wl,-fatal_warnings", "-Wl,-dependency_info,$(out).d"]
    end
    rpath_links = Sys.iswindows(platform) ? String[] : String["-Wl,-rpath-link,$(d)" for d in job.search_dirs]
    # The dynamic libraries linked must not leave symbols undefined either
    shlib_undefined = Sys.iswindows(platform) ? String[] : String["-Wl,--no-allow-shlib-undefined"]
    # On FreeBSD, executables define these for the libraries (including libc), in `crt1.o`
    if Sys.isfreebsd(platform)
        append!(shlib_undefined, ["-Wl,--defsym=environ=0", "-Wl,--defsym=__progname=0"])
    end
    return String["-shared", "-nodefaultlibs", "-fno-lto", "-o", out,
                  "-Wl,--whole-archive", job.abs_path, "-Wl,--no-whole-archive",
                  "-Wl,--start-group", job.inputs..., "-Wl,--end-group",
                  rpath_links..., libs..., "-Wl,--no-undefined", shlib_undefined..., "-Wl,--dependency-file=$(out).d"]
end

# The files that a linker read, from the dependency file that it wrote
function linked_files(dep_file::String, platform::AbstractPlatform)
    contents = read(dep_file, String)
    if Sys.isapple(platform)
        # NUL-terminated records, whose first byte is 0x10 for a file that was read.  lld
        # lists an archive's members too, by name only.
        return String[r[2:end] for r in split(contents, '\0') if startswith(r, "\x10/")]
    end
    # A Makefile rule for the output, with one file on each line after the first
    files = String[]
    for line in Iterators.drop(eachsplit(contents, '\n'), 1)
        path = lstrip(chopsuffix(line, " \\"))
        # lld escapes special characters, GNU ld does not
        if !isfile(path)
            path = replace(path, "\\ " => " ", "\\#" => "#", "\$\$" => "\$")
        end
        push!(files, path)
        endswith(line, '\\') || break
    end
    return files
end

# The `files` that are not within `roots`, once symlinks and `..` are resolved
function files_outside(files::Vector{String}, roots::Vector{String})
    allowed = [realpath(r) for r in roots if ispath(r)]
    return filter(unique(files)) do file
        !isfile(file) || !any(root -> path_within(realpath(file), root), allowed)
    end
end

"""
    compiler_builtins(cc::Cmd, platform, toolchain_prefix)

The archives of the compilers' own support libraries (e.g. for 128-bit arithmetic), in link
order.  Every link needs them, and no product lists them: any archive may hold code from
either GCC or Clang, and only the platform decides which libraries serve both.
"""
function compiler_builtins(cc::Cmd, platform::AbstractPlatform, toolchain_prefix::String)
    if !Sys.isapple(platform)
        # On FreeBSD, this is the base system's, which is compiler-rt
        return String[readchomp(`$(cc) -print-file-name=libgcc.a`)]
    end
    # Clang prints the name that compiler-rt has on other platforms, in the right directory
    compiler_rt = joinpath(dirname(readchomp(`$(cc) -print-libgcc-file-name`)), "libclang_rt.osx.a")
    # GCC's has functions for `__float128` that compiler-rt lacks.  Where both have a
    # function, compiler-rt's follows the platform's calling convention.
    libgcc = only(joinpath(root, "libgcc.a") for (root, _, files) in walkdir(toolchain_prefix; follow_symlinks = true)
                                             if "libgcc.a" in files)
    return String[compiler_rt, libgcc]
end

"""
    run_links(platform, jobs::Vector{LinkJob})

Runs each link of `jobs` with the C toolchain for `platform`, in the toolchain's
environment only.  Returns, for each, `nothing` if it linked, or what went wrong.
"""
function run_links(platform::AbstractPlatform, jobs::Vector{LinkJob})
    toolchain, toolchain_prefix = deployed_link_toolchain(platform)
    base_env = Dict{String,String}("PATH" => "/usr/bin:/bin", "HOME" => tempdir())
    return with_cxx_csls(path_appending_merge(toolchain_env(toolchain, toolchain_prefix), base_env)) do env
        cc = env[string(first(toolchain.env_prefixes), "CC")]
        builtins = compiler_builtins(setenv(`$(cc)`, env), platform, toolchain_prefix)
        mktempdir() do out_dir
            map(enumerate(jobs)) do (i, job)
                out = joinpath(out_dir, "trial_$(i).$(platform_dlext(platform))")
                errors = IOBuffer()
                cmd = setenv(`$(cc) $(link_args(job, platform, out; builtins))`, env)
                proc = run(pipeline(ignorestatus(cmd); stdout = devnull, stderr = errors))
                if !success(proc)
                    return String(take!(errors))
                end
                # Nothing from this machine may make the link succeed
                outside = files_outside(linked_files("$(out).d", platform), [job.roots..., toolchain_prefix, out_dir])
                if !isempty(outside)
                    return "Linked, but read files that are not the toolchain's or the libraries it was given: $(join(outside, ", "))"
                end
                return nothing
            end
        end
    end
end

# The start of a linker's errors
function link_failure_message(output::AbstractString; max_lines::Int = 20)
    lines = [l for l in split(output, '\n') if !isempty(strip(l))]
    if length(lines) > max_lines
        lines = vcat(lines[1:max_lines], "... ($(length(lines) - max_lines) more lines)")
    end
    return join(lines, '\n')
end

"""
    check_static_links!(pass_results, artifact_dir, libs, info::AuditInfo; platform)

Check that each static archive among `libs` links with only the libraries its product
lists as dependencies, by linking all of it into a dynamic library, adding to
`pass_results` under `"static_links"`.  `info.deps` must hold every JLL those lists lead
to, including indirect ones.  An archive that is not usable (see `archive_problem()`), or
that lists a library that does not exist or is not usable, fails; one whose dependencies'
files are not available is reported with a warning.
"""
function check_static_links!(pass_results::Dict{String,Vector{PassResult}}, artifact_dir::String,
                             libs::Vector{<:AbstractJLLProduct}, info::AuditInfo;
                             platform::AbstractPlatform)
    pass_name = "static_links"
    jobs = LinkJob[]
    for lib in libs
        isa(lib, JLLStaticLibraryProduct) || continue
        problem = archive_problem(joinpath(artifact_dir, lib.path))
        if problem !== nothing
            push_result!(pass_results, pass_name, :fail, lib.path, problem)
            continue
        end
        job, problems, unavailable = link_job(artifact_dir, libs, info, lib)
        if !isempty(problems)
            push_result!(pass_results, pass_name, :fail, lib.path, "Lists unusable libraries: $(join(problems, "; "))")
            continue
        elseif !isempty(unavailable)
            names = join(("'$(name)'" for name in unavailable), ", ")
            push_result!(pass_results, pass_name, :warn, lib.path, "Not checked, as the files of $(names) are not available")
            continue
        end
        push!(jobs, job)
    end
    isempty(jobs) && return nothing
    for (job, problem) in zip(jobs, run_links(platform, jobs))
        if problem === nothing
            push_result!(pass_results, pass_name, :success, job.rel_path,
                         "Links as a dynamic library, with all of its members")
        else
            push_result!(pass_results, pass_name, :fail, job.rel_path,
                         "Unable to link as a dynamic library with all of its members:\n$(link_failure_message(problem))")
        end
    end
    return nothing
end

"""
    audit_static_libraries(artifact_dir, libs, info::AuditInfo; platform)

Audits the static archives of a JLL as it is published: `libs` are the library products
of its build for `platform`, in `artifact_dir`, and `info.deps` describes every JLL their
dependencies lead to, including indirect ones (see `AuditDependencyInfo(::JLLInfo, platform)`).
Returns the pass results; use `success()` on them to see whether the archives pass.

Checks:
- `static_links`: each archive links with only the libraries its product lists (see
  `check_static_links!()`).
"""
function audit_static_libraries(artifact_dir::String, libs::Vector{<:AbstractJLLProduct},
                                info::AuditInfo; platform::AbstractPlatform)
    pass_results = Dict{String,Vector{PassResult}}()
    check_static_links!(pass_results, artifact_dir, libs, info; platform)
    return pass_results
end
