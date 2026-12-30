using Test, BinaryBuilderAuditor, Base.BinaryPlatforms, ObjectFile, BinaryBuilderToolchains, BinaryBuilderProducts, TreeArchival
using BinaryBuilderAuditor: get_soname, ensure_sonames!, ensure_codesigned!, relink_absolute_dependencies!, rpaths_consistent!, resolve_dynamic_links!

include(joinpath(dirname(@__DIR__), "CodeSignatureUtils.jl"))

# Whether the scan's `lstat()` of every binary object is that of the file on disk now.
# `hardlinks()` relies on it: a stale one can match the inode that the filesystem gives
# to the next file that a tool writes.
scan_is_current(scan) = all(keys(scan.binary_objects)) do p
    st = lstat(joinpath(scan.prefix, p))
    (scan.files[p].device, scan.files[p].inode) == (st.device, st.inode)
end

@testset "ensure_codesigned!" begin
    libplus_c_path = joinpath(dirname(@__DIR__), "source", "libplus.c")
    libmult_c_path = joinpath(dirname(@__DIR__), "source", "libmult.c")

    for target in (Platform("aarch64", "macos"; os_version=v"20"), Platform("x86_64", "macos"; os_version=v"18"))
        toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target); use_ccache=false)
        mktempdir() do prefix
            prefix = realpath(prefix)
            mkpath(joinpath(prefix, "lib"))
            mkpath(joinpath(prefix, "bin"))
            libplus_path = joinpath(prefix, "lib", "libplus.1.dylib")
            libmult_path = joinpath(prefix, "lib", "libmult.2.dylib")
            tool_path = joinpath(prefix, "bin", "tool")
            tool_link_path = joinpath(prefix, "bin", "tool-hardlink")
            obj_path = joinpath(prefix, "lib", "plus.o")
            main_c_path = joinpath(prefix, "main.c")
            write(main_c_path, "int plus(int, int);\nint mult(int, int);\nint main() { return mult(1, 0) + plus(1, -1); }\n")

            # Libraries with absolute install names and an executable that links them
            # by those names, so the auditor has to edit all three files.
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path)`, env))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) $(libplus_path)`, env))
                run(setenv(`$(env["CC"]) -o $(tool_path) $(main_c_path) $(libmult_path) $(libplus_path)`, env))
                run(setenv(`$(env["CC"]) -c -o $(obj_path) $(libplus_c_path)`, env))
            end
            rm(main_c_path)
            hardlink(tool_path, tool_link_path)
            obj_contents = read(obj_path)

            products = [LibraryProduct("libplus", :libplus), LibraryProduct("libmult", :libmult)]
            scan = scan_files(prefix, target, products)
            result = AuditResult(scan)
            ensure_sonames!(result)
            @test scan_is_current(scan)
            relink_absolute_dependencies!(result)
            @test scan_is_current(scan)
            # Rewriting the executable through one name rewrites all of its names
            @test stat(tool_path).inode == stat(tool_link_path).inode
            resolve_dynamic_links!(result, AuditInfo())
            rpaths_consistent!(result, AuditInfo())
            @test scan_is_current(scan)
            @test success(result.pass_results)

            # The edits leave the linker's signatures behind (or none at all)
            for p in (libplus_path, libmult_path, tool_path)
                @test codesignature_status(p) != :adhoc
            end

            ensure_codesigned!(result)
            @test success(result.pass_results)
            @test scan_is_current(scan)
            for p in (libplus_path, libmult_path, tool_path, tool_link_path)
                @test codesignature_status(p) == :adhoc
            end
            # The hard-linked copy is signed once and stays a hard link; object files are not signed at all
            @test stat(tool_path).inode == stat(tool_link_path).inode
            @test scan.files["bin/tool"].inode == scan.files["bin/tool-hardlink"].inode
            signed = [r.identifier for r in result.pass_results["ensure_codesigned!"]]
            @test sort(signed) == ["bin/tool", "lib/libmult.2.dylib", "lib/libplus.1.dylib"]
            @test read(obj_path) == obj_contents

            # Signing again is a no-op
            pre_treehash = treehash(prefix)
            ensure_codesigned!(result)
            @test treehash(prefix) == pre_treehash

            # A file `ldid` cannot sign is reported
            write(libplus_path, "I am not a Mach-O file anymore")
            result = AuditResult(scan)
            ensure_codesigned!(result)
            @test !success(result.pass_results)
            @test any(r.identifier == "lib/libplus.1.dylib" && r.status == :fail for r in result.pass_results["ensure_codesigned!"])
        end
    end

    # Nothing to do on other platforms
    target = Platform("x86_64", "linux")
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target); use_ccache=false)
    mktempdir() do prefix
        mkpath(joinpath(prefix, "lib"))
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -o $(joinpath(prefix, "lib", "libplus.so")) -shared $(libplus_c_path)`, env))
        end
        result = AuditResult(scan_files(prefix, target))
        pre_treehash = treehash(prefix)
        ensure_codesigned!(result)
        @test treehash(prefix) == pre_treehash
        @test !haskey(result.pass_results, "ensure_codesigned!")
    end
end

@testset "audit! signs macOS binaries" begin
    target = Platform("aarch64", "macos"; os_version=v"20")
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target); use_ccache=false)
    mktempdir() do prefix
        prefix = realpath(prefix)
        mkpath(joinpath(prefix, "lib"))
        libplus_path = joinpath(prefix, "lib", "libplus.1.dylib")
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(joinpath(dirname(@__DIR__), "source", "libplus.c"))`, env))
        end
        mkpath(joinpath(prefix, "share", "licenses", "libplus"))
        touch(joinpath(prefix, "share", "licenses", "libplus", "LICENSE.md"))

        products = [LibraryProduct("libplus", :libplus)]
        result = audit!(prefix, products, AuditInfo(); platform=target)
        @test success(result)
        @test codesignature_status(libplus_path) == :adhoc

        # A read-only audit leaves the files alone
        pre_treehash = treehash(prefix)
        result = audit!(prefix, products, AuditInfo(); platform=target, readonly=true)
        @test success(result)
        @test treehash(prefix) == pre_treehash
        @test !haskey(result.pass_results, "ensure_codesigned!")
    end
end

@testset "audit! keeps every dylib's own contents" begin
    # Like GCC's runtime libraries: many dylibs with absolute install names, which the
    # auditor rewrites, some also linking another by its absolute path.  Every tool that
    # edits them (`install_name_tool`, `ldid`) writes a new file and frees the old inode,
    # which the filesystem may give to the next file written.  Each dylib must keep its
    # own contents and stay a file of its own.
    target = Platform("x86_64", "macos"; os_version=v"14")
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target); use_ccache=false)
    libplus_c_path = joinpath(dirname(@__DIR__), "source", "libplus.c")
    libmult_c_path = joinpath(dirname(@__DIR__), "source", "libmult.c")
    names = ["libasan.6", "libatomic.1", "libgcc_s.1.1", "libgcc_s.1", "libgomp.1",
             "libitm.1", "libquadmath.0", "libssp.0", "libubsan.1"]
    mktempdir() do prefix
        prefix = realpath(prefix)
        libdir = joinpath(prefix, "x86_64-apple-darwin14", "lib")
        mkpath(libdir)
        with_toolchains([toolchain]) do _, env
            # libtool links each with `-install_name <libdir>/<name>`
            link(name, srcs) = run(setenv(`$(env["CC"]) -o $(libdir)/$(name).dylib -shared $(srcs) -Wl,-install_name,$(libdir)/$(name).dylib`, env))
            link("libgcc_s.1.1", `$(libplus_c_path)`)
            for name in names
                name == "libgcc_s.1.1" && continue
                link(name, name in ("libasan.6", "libubsan.1") ? `$(libmult_c_path) $(libdir)/libgcc_s.1.1.dylib` : `$(libplus_c_path)`)
            end
        end
        mkpath(joinpath(prefix, "share", "licenses", "libgcc_s"))
        touch(joinpath(prefix, "share", "licenses", "libgcc_s", "LICENSE.md"))

        result = audit!(prefix, [LibraryProduct("x86_64-apple-darwin14/lib/libgcc_s", :libgcc_s)], AuditInfo(); platform=target)
        @test success(result)
        @test scan_is_current(result.scan)
        for name in names
            lib_path = joinpath(libdir, "$(name).dylib")
            @test readmeta(ohs -> get_soname(only(ohs)), lib_path) == "@rpath/$(name).dylib"
            @test stat(lib_path).nlink == 1
            @test codesignature_status(lib_path) == :adhoc
        end
        for name in ("libasan.6", "libubsan.1")
            deps = readmeta(ohs -> [path(dl) for dl in DynamicLinks(only(ohs))], joinpath(libdir, "$(name).dylib"))
            @test "@rpath/libgcc_s.1.1.dylib" in deps
        end
    end
end
