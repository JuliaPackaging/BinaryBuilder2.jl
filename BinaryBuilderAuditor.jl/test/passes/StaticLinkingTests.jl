using Test, BinaryBuilderAuditor, JLLGenerator, BinaryBuilderToolchains, Base.BinaryPlatforms, Pkg
using BinaryBuilderAuditor: archive_problem, files_outside, link_args, link_job, linked_files, LinkJob, PassResult

@testset "files_outside" begin
    mktempdir() do root
        mktempdir() do elsewhere
            inside, outside = joinpath(root, "libz.a"), joinpath(elsewhere, "libc.so")
            touch(inside); touch(outside)
            @test files_outside([inside, outside, outside], [root]) == [outside]
            @test isempty(files_outside([inside, outside], [root, elsewhere]))
            @test files_outside(["/nonexistent/libfoo.so"], [root]) == ["/nonexistent/libfoo.so"]

            # Paths are resolved first, so neither a symlink nor `..` leads out of a root
            symlink(outside, joinpath(root, "libc.so"))
            dotdot = joinpath(root, "..", basename(elsewhere), "libc.so")
            @test files_outside([joinpath(root, "libc.so"), dotdot], [root]) ==
                  [joinpath(root, "libc.so"), dotdot]
        end
    end
end

@testset "linked_files" begin
    linux, freebsd, macos = Platform("x86_64", "linux"), Platform("x86_64", "freebsd"), Platform("x86_64", "macos")
    mktempdir() do dir
        paths = [joinpath(dir, name) for name in ("libz.a", "a b.o", "c\$d.o", "e#f.o")]
        foreach(touch, paths)
        dep = joinpath(dir, "out.d")
        phony(paths) = join("\n$(p):\n" for p in paths)

        # GNU ld
        write(dep, "out.so: \\\n  ", join(paths, " \\\n  "), "\n", phony(paths))
        @test linked_files(dep, linux) == paths

        # lld for ELF
        escaped = [replace(p, " " => "\\ ", "#" => "\\#", "\$" => "\$\$") for p in paths]
        write(dep, "out.so: \\\n ", join(escaped, " \\\n "), "\n", phony(escaped))
        @test linked_files(dep, freebsd) == paths

        # macOS: 0x00 is the version, 0x11 a file that was not found, 0x40 the output
        write(dep, "\0LLD 17.0.6\0", join("\x10$(p)\0" for p in paths), "\x10member.o\0", "\x11/usr/lib/libz.so\0", "@out.dylib\0")
        @test linked_files(dep, macos) == paths
    end
end

@testset "Windows C runtimes" begin
    # The platform alone decides which C runtime a Windows link gets
    job = LinkJob("lib/libz.a", "/p/lib/libz.a", String[], String[], ["advapi32", "kernel32", "msvcrt", "ucrt"], String[])
    for (platform, crt, other) in ((Platform("x86_64", "windows"), "-lmsvcrt", "-lucrt"),
                                   (Platform("x86_64", "windows"; libc="ucrt"), "-lucrt", "-lmsvcrt"))
        args = link_args(job, platform, "/out/trial.dll")
        @test count(==(crt), args) == 1
        @test other ∉ args
        # The MinGW runtime's own objects may need the listed libraries
        group = args[findlast(==("-Wl,--start-group"), args):findlast(==("-Wl,--end-group"), args)]
        @test "-ladvapi32" in group && "-lmingwex" in group
    end
end

@testset "archive_problem import libraries" begin
    # An import library is an archive of short import objects, one per symbol
    function import_object(symbol, dll)
        names = "$(symbol)\0$(dll)\0"
        io = IOBuffer()
        write(io, UInt16(0), UInt16(0xffff), UInt16(0), UInt16(0x8664), UInt32(0),
                  UInt32(sizeof(names)), UInt16(0), UInt16(1 << 2), names)
        return take!(io)
    end
    mktempdir() do dir
        path = joinpath(dir, "libfoo.dll.a")
        open(path, "w") do io
            data = import_object("foo", "foo.dll")
            write(io, "!<arch>\n", rpad("foo.dll/", 16), rpad("0", 12), rpad("0", 6), rpad("0", 6),
                      rpad("644", 8), rpad(string(length(data)), 10), "`\n", data)
        end
        @test archive_problem(path) == "Is an import library for 'foo.dll', not a static archive"
    end
end

@testset "archive_problem objects without symbols" begin
    # A Mach-O object with no load commands, and so no symbol table
    mktempdir() do dir
        path = joinpath(dir, "libempty.a")
        open(path, "w") do io
            data = reinterpret(UInt8, UInt32[0xfeedfacf, 0x01000007, 3, 1, 0, 0, 0, 0])
            write(io, "!<arch>\n", rpad("empty.o/", 16), rpad("0", 12), rpad("0", 6), rpad("0", 6),
                      rpad("644", 8), rpad(string(length(data)), 10), "`\n", data)
        end
        @test archive_problem(path) === nothing
    end
end

@testset "link_job aliases" begin
    # An alias of the dynamic library names its archive too
    shared = JLLLibraryProduct(:libfoo, "lib/libfoo.so", [], []; aliases = [:foo_alias])
    archive = JLLStaticLibraryProduct(:libfoo, "lib/libfoo.a")
    user(name) = JLLStaticLibraryProduct(:libuser, "lib/libuser.a"; deps = [JLLLibraryDep(nothing, name)])
    alias_archive = JLLStaticLibraryProduct(:foo_alias, "lib/libfoo_alias.a")
    mktempdir() do p
        mkpath(joinpath(p, "lib"))
        for name in ("libfoo.a", "libfoo_alias.a")
            write(joinpath(p, "lib", name), "!<arch>\n")
        end
        inputs(libs, name) = link_job(p, AbstractJLLProduct[libs..., user(name)], AuditInfo(), user(name))[1].inputs
        @test inputs([shared, archive], :foo_alias) == [joinpath(p, "lib/libfoo.a")]
        @test inputs([shared, archive], :libfoo) == [joinpath(p, "lib/libfoo.a")]

        # ... unless an archive has the alias as its own name
        @test inputs([shared, archive, alias_archive], :foo_alias) == [joinpath(p, "lib/libfoo_alias.a")]
    end
end

@testset "AuditDependencyInfo from JLL.toml" begin
    platform = Platform("x86_64", "linux")
    libs = AbstractJLLProduct[JLLLibraryProduct(:libz, "lib/libz.so.1", [], []), JLLStaticLibraryProduct(:libz, "lib/libz.a")]
    mktempdir() do depot
        pushfirst!(DEPOT_PATH, depot)
        try
            # Only library products are kept, and the artifact is found in the depots
            treehash = Pkg.Artifacts.create_artifact(dir -> touch(joinpath(dir, "marker")))
            build(artifact) = JLLBuildInfo(; src_version = "1.0", platform, name = "Zlib", artifact,
                                           licenses = [JLLBuildLicense("LICENSE.md", JLLGenerator.get_license_text("MIT"))],
                                           products = [libs..., JLLExecutableProduct(:zpipe, "bin/zpipe")])
            jll(artifact) = JLLInfo(; name = "Zlib", version = v"1.0.0", builds = [build(artifact)])
            info = AuditDependencyInfo(jll(JLLArtifactBinding(; treehash = bytes2hex(treehash.bytes))), platform)
            @test info.libs == libs
            @test isfile(joinpath(info.artifact_dir, "marker"))

            # An artifact that is not installed, or a library bundled with Julia, has no files here
            missing_artifact = JLLArtifactBinding(; treehash = "0"^40)
            @test AuditDependencyInfo(jll(missing_artifact), platform).artifact_dir === nothing
            @test AuditDependencyInfo(jll(JuliaBundledPath("private_shlibdir")), platform).artifact_dir === nothing
        finally
            popfirst!(DEPOT_PATH)
        end
    end
end

@testset "check_static_links! with FreeBSD's libc" begin
    target_platform = Platform("x86_64", "freebsd"; os_version=v"14.1")
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target_platform); use_ccache=false)
    mktempdir() do prefix
        mkpath(joinpath(prefix, "lib"))
        c, obj = joinpath(prefix, "say.c"), joinpath(prefix, "say.o")
        write(c, "int puts(const char *);\nint say(void) { return puts(\"hello\"); }\n")
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(c)`, env))
            run(setenv(`$(env["AR"]) rcs $(joinpath(prefix, "lib", "libsay.a")) $(obj)`, env))
        end
        say = JLLStaticLibraryProduct(:libsay, "lib/libsay.a"; system_deps = ["c"])
        results = audit_static_libraries(prefix, AbstractJLLProduct[say], AuditInfo(); platform = target_platform)
        @test only(results["static_links"]).status == :success
    end
end

for target_platform in (Platform("x86_64", "linux"), Platform("aarch64", "macos"; os_version=v"20"))
@testset "check_static_links! - $(triplet(target_platform))" begin
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target_platform); use_ccache=false)
    source(name) = joinpath(dirname(@__DIR__), "source", "$(name).c")
    sonames = Dict("libplus" => versioned_shlib("libplus", 1, target_platform),
                   "libmult" => versioned_shlib("libmult", 2, target_platform))

    # Build `libplus` and `libmult` (which calls `plus`) into `dir/lib`, as shared libraries
    # and as archives; `libmult` is linked against the `libplus` in `plus_dir/lib`
    function build(dir; names = ("libplus", "libmult"), plus_dir = dir, shared = true)
        libdir = joinpath(dir, "lib")
        mkpath(libdir)
        with_toolchains([toolchain]) do _, env
            for name in names
                if shared
                    extra = name == "libmult" ? [joinpath(plus_dir, "lib", sonames["libplus"])] : String[]
                    run(setenv(`$(env["CC"]) -o $(joinpath(libdir, sonames[name])) -shared $(source(name)) $(extra) $(soname_flag(target_platform, sonames[name]))`, env))
                end
                obj = joinpath(libdir, "$(name).o")
                run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(source(name))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "$(name).a")) $(obj)`, env))
                rm(obj)
            end
        end
    end

    # Library products as `JLL.toml` describes them
    shared(name; deps = JLLLibraryDep[]) = JLLLibraryProduct(Symbol(name), joinpath("lib", sonames[name]), deps, String[])
    archive(name; deps = JLLLibraryDep[], system_deps = String[]) =
        JLLStaticLibraryProduct(Symbol(name), "lib/$(name).a"; deps, system_deps)

    function audit(dir, libs; info = AuditInfo())
        return audit_static_libraries(dir, AbstractJLLProduct[libs...], info; platform = target_platform)
    end
    outcome(results, path) = only(r for r in results["static_links"] if r.identifier == path)

    mktempdir() do prefix
        build(prefix)
        plus_dep = JLLLibraryDep(nothing, :libplus)

        # Each archive links with what its product lists
        results = audit(prefix, [
            shared("libplus"), archive("libplus"),
            shared("libmult"; deps = [plus_dep]), archive("libmult"; deps = [plus_dep]),
        ])
        @test success(results)
        @test outcome(results, "lib/libplus.a").status == :success
        @test outcome(results, "lib/libmult.a").status == :success

        # Listing less than it needs does not link, and the linker says why
        results = audit(prefix, [shared("libplus"), archive("libmult")])
        @test !success(results)
        failure = outcome(results, "lib/libmult.a")
        @test failure.status == :fail && contains(failure.message, "plus")
    end

    # A dependency's archive is linked from where its JLL's artifact is
    mktempdir() do dir
        dep, prefix = joinpath(dir, "dep"), joinpath(dir, "prefix")
        build(dep; names = ("libplus",))
        build(prefix; names = ("libmult",), shared = false)
        plus_libs = AbstractJLLProduct[shared("libplus"), archive("libplus")]
        mult = archive("libmult"; deps = [JLLLibraryDep(:Plus_jll, :libplus)], system_deps = ["c"])
        info = AuditInfo(Dict(:Plus_jll => AuditDependencyInfo(plus_libs; artifact_dir = dep)))
        @test outcome(audit(prefix, [mult]; info), "lib/libmult.a").status == :success

        # Without its files, the archive cannot be checked, which is a warning
        for away in (AuditInfo(Dict(:Plus_jll => AuditDependencyInfo(plus_libs))), AuditInfo())
            results = audit(prefix, [mult]; info = away)
            @test !success(results)
            warning = outcome(results, "lib/libmult.a")
            @test warning.status == :warn && contains(warning.message, "Plus_jll")
        end

        # Listing a library that the JLL does not have fails, even when nothing needs it
        for (dep, desc) in ((JLLLibraryDep(:Plus_jll, :libnope), "'libnope' of 'Plus_jll'"),
                            (JLLLibraryDep(nothing, :libnope), "'libnope' of this JLL"))
            nope = archive("libmult"; deps = [mult.deps..., dep], system_deps = ["c"])
            failure = outcome(audit(prefix, [nope]; info), "lib/libmult.a")
            @test failure.status == :fail && contains(failure.message, desc)
        end
    end

    # GCC's code links on every platform, with the functions that only `libgcc` has
    if Sys.isapple(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "quad.c"), "__float128 quad(__float128 a, __float128 b) { return a / b; }\n")
            gcc = CToolchain(CrossPlatform(BBHostPlatform() => target_platform); vendor=:gcc, use_ccache=false)
            with_toolchains([gcc]) do _, env
                obj = joinpath(libdir, "quad.o")
                run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(joinpath(prefix, "quad.c"))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libquad.a")) $(obj)`, env))
                rm(obj)
            end
            @test outcome(audit(prefix, [archive("libquad")]), "lib/libquad.a").status == :success
        end
    end

    # Nothing is linked that the products do not list, except for the compiler's builtins
    # (here `__divti3`), which a shared library links statically, never listing them
    if Sys.islinux(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "quot.c"), "__int128 quot(__int128 a, __int128 b) { return a / b; }\n")
            write(joinpath(prefix, "wave.c"), "double sin(double);\ndouble wave(double x) { return sin(x); }\n")
            with_toolchains([toolchain]) do _, env
                for name in ("quot", "wave")
                    obj = joinpath(libdir, "$(name).o")
                    run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(joinpath(prefix, "$(name).c"))`, env))
                    run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "lib$(name).a")) $(obj)`, env))
                    rm(obj)
                end
            end
            check(name, system_deps) = outcome(audit(prefix, [archive(name; system_deps)]), "lib/$(name).a")
            @test check("libquot", ["c"]).status == :success
            # ... and `libm` is not linked unless the product lists it
            failure = check("libwave", ["c"])
            @test failure.status == :fail && contains(failure.message, "sin")
            @test check("libwave", ["c", "m"]).status == :success
        end
    end

    # Archives must be position-independent, as they may be linked into a shared library
    if Sys.islinux(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "count.c"), "int counter;\nint bump(void) { return ++counter; }\n")
            with_toolchains([toolchain]) do _, env
                obj = joinpath(libdir, "count.o")
                run(setenv(`$(env["CC"]) -c -fno-pic -o $(obj) $(joinpath(prefix, "count.c"))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libcount.a")) $(obj)`, env))
                rm(obj)
            end
            failure = outcome(audit(prefix, [archive("libcount")]), "lib/libcount.a")
            @test failure.status == :fail && contains(failure.message, "-fPIC")
        end
    end

    # Only archives that any linker can use pass: not other files, nor GCC LTO objects
    # without machine code; LTO objects that have it link like any other
    if Sys.islinux(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            build(prefix; names = ("libplus",))
            touch(joinpath(libdir, "libempty.a"))
            cp(joinpath(libdir, sonames["libplus"]), joinpath(libdir, "libshared.a"))
            write(joinpath(prefix, "f.c"), "int f(int x) { return x + 1; }\n")
            with_toolchains([toolchain]) do _, env
                for (name, flags) in (("libslim", `-flto`), ("libfat", `-flto -ffat-lto-objects`))
                    obj = joinpath(libdir, "$(name).o")
                    run(setenv(`$(env["CC"]) -c -fPIC $(flags) -o $(obj) $(joinpath(prefix, "f.c"))`, env))
                    run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "$(name).a")) $(obj)`, env))
                    rm(obj)
                end
            end
            check(name) = outcome(audit(prefix, [archive(name; system_deps = ["c"])]), "lib/$(name).a")
            for name in ("libempty", "libshared")
                failure = check(name)
                @test failure.status == :fail && failure.message == "Not a static archive"
            end
            failure = check("libslim")
            @test failure.status == :fail && contains(failure.message, "-ffat-lto-objects")
            @test check("libfat").status == :success

            # ... and the archives of dependencies are held to the same
            user = archive("libplus"; deps = [JLLLibraryDep(nothing, :libslim)], system_deps = ["c"])
            failure = outcome(audit(prefix, [user, archive("libslim")]), "lib/libplus.a")
            @test failure.status == :fail && contains(failure.message, "'libslim' of this JLL")
        end
    end

    # LLVM bitcode (`clang -flto`) only links with LLVM linkers as new as its compiler
    mktempdir() do prefix
        libdir = joinpath(prefix, "lib")
        mkpath(libdir)
        write(joinpath(prefix, "f.c"), "int f(int x) { return x + 1; }\n")
        clang = CToolchain(CrossPlatform(BBHostPlatform() => target_platform); use_ccache=false, vendor=:clang)
        with_toolchains([clang]) do _, env
            obj = joinpath(libdir, "libbitcode.o")
            run(setenv(`$(env["CC"]) -c -fPIC -flto -o $(obj) $(joinpath(prefix, "f.c"))`, env))
            run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libbitcode.a")) $(obj)`, env))
            rm(obj)
        end
        failure = outcome(audit(prefix, [archive("libbitcode"; system_deps = ["c"])]), "lib/libbitcode.a")
        @test failure.status == :fail && contains(failure.message, "LLVM bitcode")
    end

    # A dynamic library linked must not leave symbols undefined either
    if Sys.islinux(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "bad.c"), "void missing(void);\nvoid bad(void) { missing(); }\n")
            write(joinpath(prefix, "caller.c"), "void bad(void);\nvoid caller(void) { bad(); }\n")
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -shared -fPIC -o $(joinpath(libdir, "libbad.so")) $(joinpath(prefix, "bad.c"))`, env))
                obj = joinpath(libdir, "caller.o")
                run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(joinpath(prefix, "caller.c"))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libcaller.a")) $(obj)`, env))
                rm(obj)
            end
            bad = JLLLibraryProduct(:libbad, "lib/libbad.so", [], [])
            caller = archive("libcaller"; deps = [JLLLibraryDep(nothing, :libbad)], system_deps = ["c"])
            failure = outcome(audit(prefix, [bad, caller]), "lib/libcaller.a")
            @test failure.status == :fail && contains(failure.message, "missing")
        end
    end

    # Clang's builtins are linked on macOS too (here `__isPlatformVersionAtLeast`)
    if Sys.isapple(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "newer.c"), "int newer(void) { if (__builtin_available(macOS 99, *)) return 1; return 0; }\n")
            with_toolchains([toolchain]) do _, env
                obj = joinpath(libdir, "newer.o")
                run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(joinpath(prefix, "newer.c"))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libnewer.a")) $(obj)`, env))
                rm(obj)
            end
            @test outcome(audit(prefix, [archive("libnewer"; system_deps = ["System"])]), "lib/libnewer.a").status == :success
        end
    end

    # Members built for another architecture are not skipped
    if Sys.isapple(target_platform)
        mktempdir() do prefix
            libdir = joinpath(prefix, "lib")
            mkpath(libdir)
            write(joinpath(prefix, "other.c"), "int other(void) { return 1; }\n")
            x86_64 = CToolchain(CrossPlatform(BBHostPlatform() => Platform("x86_64", "macos"; os_version=v"20")); use_ccache=false)
            with_toolchains([x86_64]) do _, env
                obj = joinpath(libdir, "other.o")
                run(setenv(`$(env["CC"]) -c -fPIC -o $(obj) $(joinpath(prefix, "other.c"))`, env))
                run(setenv(`$(env["AR"]) rcs $(joinpath(libdir, "libother.a")) $(obj)`, env))
                rm(obj)
            end
            @test outcome(audit(prefix, [archive("libother")]), "lib/libother.a").status == :fail
        end
    end
end
end
