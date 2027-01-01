using ObjectFile, ObjectFile.ELF, Base.BinaryPlatforms

"""
    is_for_platform(h::ObjectHandle, platform::AbstractPlatform)

Returns `true` if the given `ObjectHandle` refers to an object of the given
`platform`; E.g. if the given `platform` is for AArch64 Linux, then `h` must
be an `ELFHandle` with `h.header.e_machine` set to `ELF.EM_AARCH64`.

In particular, this method and [`platform_for_object()`](@ref) both exist
because the latter is not smart enough to deal with `:glibc` and `:musl` yet.
"""
function is_for_platform(h::ObjectHandle, platform::AbstractPlatform)
    if Sys.islinux(platform) || Sys.isfreebsd(platform)
        # First off, if h isn't an ELF object, quit out
        if !(h isa ELFHandle)
            return false
        end
        # If the ELF object has an OSABI, check it matches platform
        if h.ei.osabi != ELF.ELF.ELFOSABI_NONE
            if Sys.islinux(platform)
                if h.ei.osabi != ELF.ELFOSABI_LINUX
                    return false
                end
            elseif Sys.isfreebsd(platform)
                if h.ei.osabi != ELF.ELFOSABI_FREEBSD
                    return false
                end
            else
                throw(ArgumentError("Unknown OS ABI type $(typeof(platform))"))
            end
        end
        # Check that the ELF arch matches our own
        m = h.header.e_machine
        if arch(platform) == "i686"
            return m == ELF.EM_386
        elseif arch(platform) == "x86_64"
            # Allow i686 on x86_64, because that's technically ok
            return m == ELF.EM_386 || m == ELF.EM_X86_64
        elseif arch(platform) == "aarch64"
            return m == ELF.EM_AARCH64
        elseif arch(platform) == "powerpc64le"
            return m == ELF.EM_PPC64
        elseif arch(platform) ∈ ("armv7l", "armv6l")
            return m == ELF.EM_ARM
        elseif arch(platform) == "riscv64"
            return m == ELF.EM_RISCV
        else
            throw(ArgumentError("Unknown $(os(platform)) architecture $(arch(platform))"))
        end
    elseif Sys.iswindows(platform)
        if !(h isa COFFHandle)
            return false
        end

        if arch(platform) == "x86_64"
            return true
        elseif arch(platform) == "i686"
            return !is64bit(h)
        else
            throw(ArgumentError("Unknown $(os(platform)) architecture $(arch(platform))"))
        end
    elseif Sys.isapple(platform)
        # We'll take any old Mach-O handle
        if !(h isa MachOHandle)
            return false
        end
        return true
    else
        throw(ArgumentError("Unkown platform $(os(platform))"))
    end
end

# Stolen from: https://github.com/JuliaLang/Pkg.jl/blob/20ceec9b8e9174f672debc1591cedc0e09f403ae/src/utils.jl#L66
function safe_realpath(path)
    if isempty(path)
        return path
    end
    if ispath(path)
        try
            return realpath(path)
        catch
            return path
        end
    end
    a, b = splitdir(path)
    return joinpath(safe_realpath(a), b)
end

"""
    capture_output(cmd::Cmd)

Run `cmd`, capturing the output into an `IOBuffer`, return the process object and
the output, converted to a `String`.
"""
function capture_output(cmd::Cmd)
    output = IOBuffer()
    proc = run(pipeline(ignorestatus(cmd); stdout=output, stderr=output))
    return proc, String(take!(output))
end

function with_writable(f::Function, path::String)
    orig_mode = nothing
    try
        if !Sys.iswritable(path)
            orig_mode = stat(path).mode
            # Make it writable by us, the owner
            chmod(path, orig_mode | 0o200)
        end
        return f()
    finally
        if orig_mode !== nothing
            chmod(path, orig_mode)
        end
    end
end

# The Mach-O load commands that name a dylib for the object to load.  ObjectFile reads only
# `LC_LOAD_DYLIB` as one; the others come back as `MachOUnknownCmd`s.
const MACHO_DEPENDENCY_CMDS = (
    ObjectFile.MachO.LC_LOAD_DYLIB,
    ObjectFile.MachO.LC_LOAD_WEAK_DYLIB,
    ObjectFile.MachO.LC_REEXPORT_DYLIB,
    ObjectFile.MachO.LC_LAZY_LOAD_DYLIB,
    ObjectFile.MachO.LC_LOAD_UPWARD_DYLIB,
)

"""
    dependency_names(oh::ObjectHandle; weak::Bool = true)

Returns the names of the libraries that `oh` loads, as recorded in it, each once.  For a Mach-O
object, these come from every load command that names a dylib to load: `LC_LOAD_DYLIB`,
`LC_LOAD_WEAK_DYLIB`, `LC_REEXPORT_DYLIB` (e.g. the `libgcc_s.1.dylib` stub that
re-exports `libgcc_s.1.1.dylib`), `LC_LAZY_LOAD_DYLIB` and `LC_LOAD_UPWARD_DYLIB`;
`weak = false` leaves out the `LC_LOAD_WEAK_DYLIB` ones, which may be missing at runtime.
"""
dependency_names(oh::ObjectHandle; weak::Bool = true) = unique!(String[path(dl) for dl in DynamicLinks(oh)])
function dependency_names(oh::ObjectFile.MachO.MachOHandle; weak::Bool = true)
    lcs = ObjectFile.MachO.MachOLoadCmds(oh)
    names = String[]
    for idx in 1:length(lcs)
        lc = lcs[idx]
        cmd = lc.header.cmd & ~ObjectFile.MachO.LC_REQ_DYLD
        if cmd ∉ MACHO_DEPENDENCY_CMDS || (!weak && cmd == ObjectFile.MachO.LC_LOAD_WEAK_DYLIB)
            continue
        end
        if cmd == ObjectFile.MachO.LC_LOAD_DYLIB
            push!(names, ObjectFile.MachO.dylib_name(lc))
        else
            # Read the command as ObjectFile reads an `LC_LOAD_DYLIB`: they share a layout
            seek(oh, lc.position)
            push!(names, ObjectFile.MachO.dylib_name(ObjectFile.MachO.MachOLoadCmd(oh, ObjectFile.MachO.MachOLoadDylibCmd{typeof(oh)}, lc.header)))
        end
    end
    # ld64 may record a dylib twice, e.g. with both `LC_LOAD_DYLIB` and `LC_REEXPORT_DYLIB`
    return unique!(names)
end

"""
    loads_libraries(oh::ObjectHandle)

Returns `true` if `oh` loads any library, see [`dependency_names()`](@ref).
"""
loads_libraries(oh::ObjectHandle) = isdynamic(oh)
loads_libraries(oh::ObjectFile.MachO.MachOHandle) = !isempty(dependency_names(oh))
