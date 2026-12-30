using ObjectFile


"""
    ensure_sonames!(scan::ScanResult)

We want all libraries to have consistent SONAMEs.  This makes it much easier to
ensure that dependencies are matched up properly when loading, since we rely
upon the dynamic linker's SONAME short-circuit when loading transitive library
dependencies. To enforce this, we ensure that every non-Windows target has a
reasonable SONAME in all of its libraries.

This function also has a side-effect of filling out `scan.soname_locator`, which
allows mapping from library SONAME to `rel_path`, which is very useful for
resolving dynamic linkage.
"""
function ensure_sonames!(result::AuditResult)
    scan, pass_results = result.scan, result.pass_results
    # Windows doesn't do SONAMEs, it just always uses the basename of the DLL.
    if Sys.iswindows(scan.platform)
        return
    end

    # `scan_files()` already found the libraries with missing SONAMEs,
    # so here all we need to do is update the binaries
    for (rel_path, soname) in scan.missing_sonames
        abs_path = abspath(scan, rel_path)
        if Sys.isapple(scan.platform)
            soname = something(framework_relpath(rel_path), soname)
            cmd = install_name_tool(scan, `-id @rpath/$(soname) $(abs_path)`)
        elseif Sys.islinux(scan.platform) || Sys.isbsd(scan.platform)
            cmd = patchelf(scan, `--set-soname $(soname) $(abs_path)`)
        end

        proc, output = with_writable(abs_path) do
            capture_output(cmd)
        end
        if !success(proc)
            push_result!(pass_results, "ensure_sonames!", :fail, rel_path, "Failed to set SONAME: $(output)")
            continue
        end

        # Refresh our ObjectHandle, since the above manipulation
        # may have completely re-arranged things.
        refresh!(scan, rel_path)
    end
end

"""
    install_names_match(result::AuditResult)

Checks that the install name (`LC_ID_DYLIB`) of every Mach-O dylib names the dylib
itself: its file name, or a symlink in its directory that resolves to it (a hard
link under another name does not count).  The binaries linked against a dylib record
its install name, and dyld loads the file of that name, so a dylib whose install name
names another file (e.g. one that holds another library's contents) is not what they
get.  Does nothing on other platforms.
"""
function install_names_match(result::AuditResult)
    scan, pass_results = result.scan, result.pass_results
    if !Sys.isapple(scan.platform)
        return
    end
    for rel_path in sort(collect(keys(scan.binary_objects)))
        oh = scan.binary_objects[rel_path]
        if !islibrary(oh)
            continue
        end
        install_name = get_soname(oh)
        if install_name === nothing
            continue
        end
        # `@rpath/Foo.framework/Versions/A/Foo` names the framework binary `Foo`
        if basename(install_name) == basename(rel_path)
            continue
        end
        named = joinpath(dirname(rel_path), basename(install_name))
        if normpath(relpath_search(scan.symlinks, named)) != rel_path
            push_result!(pass_results, "install_names_match", :fail, rel_path,
                         "Install name '$(install_name)' does not name this file")
        end
    end
end

"""
    framework_relpath(rel_path::AbstractString)

If `rel_path` is the binary of a macOS framework bundle (e.g.
`lib/Foo.framework/Versions/A/Foo` or `lib/Foo.framework/Foo`), returns its path
relative to the directory containing the bundle (`Foo.framework/Versions/A/Foo`),
which is how the binary is named in install names (`@rpath/Foo.framework/...`).
Otherwise returns `nothing`.
"""
function framework_relpath(rel_path::AbstractString)
    parts = splitpath(rel_path)
    name = parts[end]
    for idx in length(parts)-1:-1:1
        if parts[idx] == "$(name).framework"
            return join(parts[idx:end], "/")
        end
    end
    return nothing
end

function get_soname(oh::ELFHandle)
    # Get the dynamic entries, see if it contains a DT_SONAME
    es = ELFDynEntries(oh)
    soname_idx = findfirst(e -> e.entry.d_tag == ELF.DT_SONAME, es)
    if soname_idx === nothing
        # If all else fails, just return the filename.
        return nothing
    end

    # Look up the SONAME from the string table
    return strtab_lookup(es[soname_idx])
end

function get_soname(oh::MachOHandle)
    # Get the dynamic entries, see if it contains an ID_DYLIB_CMD
    lcs = MachOLoadCmds(oh)
    id_idx = findfirst(lc -> typeof(lc) <: MachOIdDylibCmd, lcs)
    if id_idx === nothing
        return nothing
    end

    # Return the Dylib ID
    return dylib_name(lcs[id_idx])
end
get_soname(oh::COFFHandle) = nothing

function get_soname(scan::ScanResult, lib::LibraryProduct)
    lib_path = relpath(scan, scan.library_products[lib])
    return get_soname(scan.binary_objects[lib_path])
end
