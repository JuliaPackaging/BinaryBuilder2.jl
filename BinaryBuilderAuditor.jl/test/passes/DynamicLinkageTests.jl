using Test, BinaryBuilderAuditor, Base.BinaryPlatforms, ObjectFile, BinaryBuilderToolchains, BinaryBuilderProducts, JLLGenerator
using BinaryBuilderAuditor: resolve_dynamic_links!, ensure_sonames!, rpaths_consistent!, relink_absolute_dependencies!

function versioned_shlib(name, major_version, platform)
    if Sys.iswindows(platform)
        return string(name, "-", major_version, ".dll")
    elseif Sys.isapple(platform)
        return string(name, ".", major_version, ".dylib")
    else
        return string(name, ".so.", major_version)
    end
end

function soname_flag(platform, soname)
    if Sys.isapple(platform)
        return "-Wl,-install_name,$(soname)"
    else
        return "-Wl,-soname,$(soname)"
    end
end

# We're gonna make use of a C toolchain for lots of these tests
for target_platform in (Platform("x86_64", "linux"), Platform("aarch64", "macos"; os_version=v"20"))
    platform = CrossPlatform(BBHostPlatform() => target_platform)
    toolchain = CToolchain(platform; use_ccache=false)

    # Use some bundled C source code from our test suite
    libplus_c_path = joinpath(dirname(@__DIR__), "source", "libplus.c")
    libmult_c_path = joinpath(dirname(@__DIR__), "source", "libmult.c")

    libplus_soname = versioned_shlib("libplus", 1, target_platform)
    libmult_soname = versioned_shlib("libmult", 2, target_platform)

    @testset "resolve_dynamic_links - $(triplet(target_platform))" begin
        # We will create a library without an SONAME by using the BB toolchain package
        mktempdir() do prefix
            # Compile the C source code into a shared library that has no SONAME.
            mkpath(joinpath(prefix, "lib"))
            libplus_path = joinpath(prefix, "lib", libplus_soname)
            libmult_path = joinpath(prefix, "lib", libmult_soname)
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path)`, env))
                symlink(libplus_soname, joinpath(prefix, "lib", "libplus$(dlext(platform))"))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib -lplus`, env))
            end

            @test isfile(joinpath(libplus_path))
            @test isfile(joinpath(libmult_path))

            # First, ensure we have SONAMEs, as those are important
            scan = scan_files(
                prefix,
                target_platform,
                [
                    LibraryProduct("libplus", :libplus),
                    LibraryProduct("libmult", :libmult),
                ],
            )
            result = AuditResult(scan)
            ensure_sonames!(result)
            @test success(result.pass_results)

            # First, resolve dynamic links when these are two librares in the same build:
            jll_lib_products = resolve_dynamic_links!(result, AuditInfo()).jll_lib_products
            @test success(result.pass_results)

            @test length(jll_lib_products) == 2
            @test jll_lib_products[2].varname == :libplus
            @test jll_lib_products[2].path == joinpath("lib", libplus_soname)
            @test isempty(jll_lib_products[2].deps)

            @test jll_lib_products[1].varname == :libmult
            @test jll_lib_products[1].path == joinpath("lib", libmult_soname)
            @test length(jll_lib_products[1].deps) == 1
            @test jll_lib_products[1].deps[1].mod === nothing
            @test jll_lib_products[1].deps[1].varname == :libplus

            # The C runtime edge is recorded as a system dependency, spelled the
            # way a link line names it, rather than dropped
            for product in jll_lib_products
                if Sys.islinux(target_platform)
                    @test "c" ∈ product.system_deps
                else
                    @test "System" ∈ product.system_deps
                end
                @test all(!contains(d, ".so") && !contains(d, ".dylib") for d in product.system_deps)
            end


            # Next, do a build where we pretend to be from two different JLLs:
            rm(joinpath(prefix, "lib"); recursive=true, force=true)
            mkpath(joinpath(prefix, "lib"))
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_soname))`, env))
                symlink(libplus_soname, joinpath(prefix, "lib", "libplus$(dlext(platform))"))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib -lplus`, env))
            end
            scan = scan_files(
                prefix,
                target_platform,
                [LibraryProduct("libmult", :libmult)],
            )
            result = AuditResult(scan)
            ensure_sonames!(result)

            jll_lib_products = resolve_dynamic_links!(result, AuditInfo(Dict(
                    :LibPlus_jll => AuditDependencyInfo([
                        JLLLibraryProduct(
                            :libplus,
                            joinpath("lib", libplus_soname),
                            [], [],
                        ),
                    ]),
                )),
            ).jll_lib_products
            @test success(result.pass_results)
            @test length(jll_lib_products) == 1
            @test jll_lib_products[1].varname == :libmult
            @test jll_lib_products[1].path == joinpath("lib", libmult_soname)
            @test length(jll_lib_products[1].deps) == 1
            @test jll_lib_products[1].deps[1].mod == :LibPlus_jll
            @test jll_lib_products[1].deps[1].varname == :libplus
        end
    end

    @testset "library aliases - $(triplet(target_platform))" begin
        mktempdir() do prefix
            mkpath(joinpath(prefix, "lib"))
            libplus_path = joinpath(prefix, "lib", libplus_soname)
            libmult_path = joinpath(prefix, "lib", libmult_soname)
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_soname))`, env))
                symlink(libplus_soname, joinpath(prefix, "lib", "libplus$(dlext(platform))"))
                # Another name for the same library, the way `libncurses` points at `libncursesw`
                symlink("libplus$(dlext(platform))", joinpath(prefix, "lib", "libplusalias$(dlext(platform))"))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib -lplus $(soname_flag(target_platform, libmult_soname))`, env))
            end

            # Declared as an alias, the other name is carried by the library's product
            scan = scan_files(prefix, target_platform, [
                LibraryProduct("libplus", :libplus; aliases = [:libplusalias]),
                LibraryProduct("libmult", :libmult),
            ])
            result = AuditResult(scan)
            ensure_sonames!(result)
            jll_lib_products = resolve_dynamic_links!(result, AuditInfo()).jll_lib_products
            @test success(result.pass_results)
            @test [p.varname for p in jll_lib_products] == [:libmult, :libplus]
            @test jll_lib_products[2].aliases == [:libplusalias]
            @test isempty(jll_lib_products[1].aliases)
            @test jll_lib_products[1].deps == [JLLLibraryDep(nothing, :libplus)]

            # Declared as a separate product, it is an error: whichever is declared first
            for products in ([LibraryProduct("libplus", :libplus), LibraryProduct("libplusalias", :libplusalias)],
                             [LibraryProduct("libplusalias", :libplusalias), LibraryProduct("libplus", :libplus)])
                err = try
                    scan_files(prefix, target_platform, products)
                    nothing
                catch e
                    e
                end
                @test isa(err, ErrorException)
                @test contains(err.msg, "both resolve to '$(joinpath("lib", libplus_soname))'")
            end
        end
    end

    @testset "update_linkage - $(triplet(target_platform))" begin
        mktempdir() do prefix
            mkpath(joinpath(prefix, "lib"))
            libplus_path = joinpath(prefix, "lib", libplus_soname)
            libmult_path = joinpath(prefix, "lib", libmult_soname)

            # The unversioned name, the way `libplus` is first built and `libmult` links to it
            libplus_linkname = "libplus$(dlext(platform))"
            if Sys.isapple(target_platform)
                libplus_linkname_id = "@rpath/$(libplus_linkname)"
                libplus_soname_id = "@rpath/$(libplus_soname)"
            else
                libplus_linkname_id = libplus_linkname
                libplus_soname_id = libplus_soname
            end

            # Build `libplus` with an unversioned SONAME and link `libmult` against it,
            # then rebuild `libplus` with its real, versioned SONAME.  This leaves
            # `libmult` depending on `libplus` through the `libplus.so` symlink,
            # which is the linkage `update_linkage!()` must rewrite.
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_linkname_id))`, env))
                symlink(libplus_soname, joinpath(prefix, "lib", libplus_linkname))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib -lplus $(soname_flag(target_platform, libmult_soname))`, env))
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_soname_id))`, env))
            end

            function libmult_deps()
                return readmeta(libmult_path) do ohs
                    return [path(dl) for dl in DynamicLinks(only(ohs))]
                end
            end
            @test libplus_linkname_id ∈ libmult_deps()

            # Make `libmult` read-only, to ensure that the rewrite can still happen
            chmod(libmult_path, 0o555)

            scan = scan_files(
                prefix,
                target_platform,
                [
                    LibraryProduct("libplus", :libplus),
                    LibraryProduct("libmult", :libmult),
                ],
            )
            @test scan.soname_forwards[libplus_linkname] == libplus_soname
            result = AuditResult(scan)
            ensure_sonames!(result)
            jll_lib_products = resolve_dynamic_links!(result, AuditInfo()).jll_lib_products
            @test success(result.pass_results)

            # The linkage was rewritten, and reported as such
            update_results = result.pass_results["update_linkage!"]
            @test only(update_results).status == :success
            @test only(update_results).identifier == joinpath("lib", libmult_soname)
            @test libplus_soname_id ∈ libmult_deps()
            @test libplus_linkname_id ∉ libmult_deps()

            # The scan's object handle was refreshed to see the rewritten linkage
            @test libplus_soname_id ∈ [path(dl) for dl in DynamicLinks(scan.binary_objects[joinpath("lib", libmult_soname)])]

            # The file permissions were restored
            @test !Sys.iswritable(libmult_path)

            # The dependency was resolved to `libplus` all the same
            libmult = only(p for p in jll_lib_products if p.varname == :libmult)
            @test libmult.deps == [JLLLibraryDep(nothing, :libplus)]

            # Running it again has nothing left to rewrite
            scan = scan_files(
                prefix,
                target_platform,
                [
                    LibraryProduct("libplus", :libplus),
                    LibraryProduct("libmult", :libmult),
                ],
            )
            result = AuditResult(scan)
            ensure_sonames!(result)
            resolve_dynamic_links!(result, AuditInfo())
            @test success(result.pass_results)
            @test !haskey(result.pass_results, "update_linkage!")
        end
    end

    @testset "relink_absolute_dependencies - $(triplet(target_platform))" begin
        mktempdir() do prefix
            prefix = realpath(prefix)
            alias = "/workspace/destdir/target-$(triplet(target_platform))"
            mkpath(joinpath(prefix, "lib"))
            mkpath(joinpath(prefix, "bin"))
            libplus_path = joinpath(prefix, "lib", libplus_soname)
            libmult_path = joinpath(prefix, "lib", libmult_soname)
            tool_path = joinpath(prefix, "bin", "tool")
            main_c_path = joinpath(prefix, "main.c")
            write(main_c_path, "int plus(int, int);\nint mult(int, int);\nint main() { return mult(1, 0) + plus(1, -1); }\n")

            # Link `libmult` against `libplus` recorded by its in-sandbox path (the way
            # `-install_name \$(libdir)/...` builds do), and `tool` against both, recording
            # `libplus` by its real path in the prefix.  Then give `libplus` its real SONAME.
            sandbox_id = joinpath(alias, "lib", libplus_soname)
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, sandbox_id))`, env))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) $(libplus_path) $(soname_flag(target_platform, Sys.isapple(target_platform) ? "@rpath/$(libmult_soname)" : libmult_soname))`, env))
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_path))`, env))
                run(setenv(`$(env["CC"]) -o $(tool_path) $(main_c_path) $(libmult_path) $(libplus_path)`, env))
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, Sys.isapple(target_platform) ? "@rpath/$(libplus_soname)" : libplus_soname))`, env))
            end
            rm(main_c_path)

            deps_of(p) = readmeta(ohs -> [path(dl) for dl in DynamicLinks(only(ohs))], p)
            @test sandbox_id ∈ deps_of(libmult_path)
            @test libplus_path ∈ deps_of(tool_path)
            # On macOS, system libraries are recorded by absolute path too
            system_deps = filter(d -> startswith(d, "/usr/lib"), deps_of(tool_path))
            @test isempty(system_deps) == !Sys.isapple(target_platform)

            products = [LibraryProduct("libplus", :libplus), LibraryProduct("libmult", :libmult)]
            scan = scan_files(prefix, target_platform, products)
            result = AuditResult(scan)
            ensure_sonames!(result)
            relink_absolute_dependencies!(result; prefix_alias=alias)
            resolve_dynamic_links!(result, AuditInfo())
            rpaths_consistent!(result, AuditInfo())
            @test success(result.pass_results)

            rpath_prefix = Sys.isapple(target_platform) ? "@rpath/" : ""
            @test deps_of(libmult_path) ⊇ ["$(rpath_prefix)$(libplus_soname)"]
            @test deps_of(tool_path) ⊇ ["$(rpath_prefix)$(libplus_soname)", "$(rpath_prefix)$(libmult_soname)"]
            for p in (libmult_path, tool_path)
                @test !any(d -> startswith(d, prefix) || startswith(d, alias), deps_of(p))
                # The scan's handles see the rewritten linkage
                @test deps_of(p) == [path(dl) for dl in DynamicLinks(scan.binary_objects[relpath(p, prefix)])]
            end
            # System libraries are left alone
            @test deps_of(tool_path) ⊇ system_deps

            # ... and the RPATHs find the relinked libraries
            origin = Sys.isapple(target_platform) ? "@loader_path" : "\$ORIGIN"
            @test readmeta(ohs -> rpaths(RPath(only(ohs))), libmult_path) == [origin]
            @test readmeta(ohs -> rpaths(RPath(only(ohs))), tool_path) == ["$(origin)/../lib"]

            libmult = only(p for p in result.jll_lib_products if p.varname == :libmult)
            @test libmult.deps == [JLLLibraryDep(nothing, :libplus)]

            # Running it again has nothing left to rewrite
            scan = scan_files(prefix, target_platform, products)
            result = AuditResult(scan)
            relink_absolute_dependencies!(result; prefix_alias=alias)
            @test !haskey(result.pass_results, "relink_absolute_dependencies!")
        end

        # A library from a dependency JLL is installed into the same prefix during the build,
        # so it is recorded by an in-prefix path too; libraries outside the prefix are left alone.
        mktempdir() do prefix
            prefix = realpath(prefix)
            alias = "/workspace/destdir/target-$(triplet(target_platform))"
            mkpath(joinpath(prefix, "lib"))
            outside_prefix = mktempdir()
            libplus_path = joinpath(outside_prefix, "lib", libplus_soname)
            mkpath(dirname(libplus_path))
            libmult_path = joinpath(prefix, "lib", libmult_soname)
            libmult_id = Sys.isapple(target_platform) ? "@rpath/$(libmult_soname)" : libmult_soname
            sandbox_id = joinpath(alias, "lib", libplus_soname)
            deps_of(p) = readmeta(ohs -> [path(dl) for dl in DynamicLinks(only(ohs))], p)
            info = AuditInfo(Dict(
                :LibPlus_jll => AuditDependencyInfo([
                    JLLLibraryProduct(:libplus, joinpath("lib", libplus_soname), [], []),
                ]),
            ))

            for (libplus_id, relinked) in ((sandbox_id, true), (libplus_path, false))
                with_toolchains([toolchain]) do _, env
                    run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_id))`, env))
                    run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) $(libplus_path) $(soname_flag(target_platform, libmult_id))`, env))
                end
                @test libplus_id ∈ deps_of(libmult_path)

                scan = scan_files(prefix, target_platform, [LibraryProduct("libmult", :libmult)])
                result = AuditResult(scan)
                relink_absolute_dependencies!(result; prefix_alias=alias)
                jll_lib_products = resolve_dynamic_links!(result, info).jll_lib_products
                @test success(result.pass_results)
                @test haskey(result.pass_results, "relink_absolute_dependencies!") == relinked
                @test ((Sys.isapple(target_platform) ? "@rpath/$(libplus_soname)" : libplus_soname) ∈ deps_of(libmult_path)) == relinked
                @test (libplus_id ∈ deps_of(libmult_path)) == !relinked
                @test only(jll_lib_products).deps == [JLLLibraryDep(:LibPlus_jll, :libplus)]
            end
            rm(outside_prefix; recursive=true)
        end
    end

    @testset "rpaths_consistent - $(triplet(target_platform))" begin
        mktempdir() do prefix
            mkpath(joinpath(prefix, "lib", "plus"))

            # First, build `libplus` in `lib/plus/libplus.so`, then link `libmult` against it
            # with no RPATH set.  Let's ensure that `rpaths_consistent!()` adds the appropriate RPATH...
            libplus_path = joinpath(prefix, "lib", "plus", libplus_soname)
            libmult_path = joinpath(prefix, "lib", libmult_soname)
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path)`, env))
                symlink(libplus_soname, joinpath(prefix, "lib", "plus", "libplus$(dlext(platform))"))
                run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib/plus -lplus`, env))
            end

            function run_scan_and_rpaths()
                scan = scan_files(prefix, target_platform, [LibraryProduct("lib/plus/libplus", :libplus)])
                result = AuditResult(scan)
                ensure_sonames!(result)
                jll_lib_products = resolve_dynamic_links!(result, AuditInfo()).jll_lib_products
                rpaths_consistent!(result, AuditInfo())
                @test success(result.pass_results)
            end
            run_scan_and_rpaths()

            readmeta(libmult_path) do ohs
                if Sys.isapple(target_platform)
                    true_rpath = "@loader_path/plus"
                else
                    true_rpath = "\$ORIGIN/plus"
                end
                @test only(rpaths(RPath(only(ohs)))) == true_rpath
            end

            # Next, tweak `libmult` to have an extra empty rpath entry, and ensure that it gets removed:
            # This doesn't work on macOS, `ldd` apparently doesn't know what to do with an empty rpath.
            if Sys.islinux(target_platform)
                with_toolchains([toolchain]) do _, env
                    run(setenv(`$(env["CC"]) -o $(libmult_path) -shared $(libmult_c_path) -L $(prefix)/lib/plus -lplus -Wl,-rpath,`, env))
                end

                readmeta(libmult_path) do ohs
                    @test any(isempty.(rpaths(RPath(only(ohs)))))
                end

                run_scan_and_rpaths()
                readmeta(libmult_path) do ohs
                    @test only(rpaths(RPath(only(ohs)))) == "\$ORIGIN/plus"
                end
            end
        end
    end

    @testset "rpaths_consistent with hard links - $(triplet(target_platform))" begin
        mktempdir() do prefix
            # Build an executable linked against `libplus`, then install it under two more
            # names, as hard links: one beside it and one in a deeper directory, the way
            # binutils installs `bin/ld`, `bin/ld.bfd` and `<target>/bin/ld`.
            mkpath(joinpath(prefix, "lib"))
            mkpath(joinpath(prefix, "bin"))
            mkpath(joinpath(prefix, "target", "bin"))
            libplus_path = joinpath(prefix, "lib", libplus_soname)
            main_c_path = joinpath(prefix, "main.c")
            write(main_c_path, "int plus(int, int);\nint main() { return plus(1, -1); }\n")
            tool_path = joinpath(prefix, "bin", "tool")
            with_toolchains([toolchain]) do _, env
                run(setenv(`$(env["CC"]) -o $(libplus_path) -shared $(libplus_c_path) $(soname_flag(target_platform, libplus_soname))`, env))
                symlink(libplus_soname, joinpath(prefix, "lib", "libplus$(dlext(platform))"))
                run(setenv(`$(env["CC"]) -o $(tool_path) $(main_c_path) -L $(prefix)/lib -lplus`, env))
            end
            rm(main_c_path)
            hardlink(tool_path, joinpath(prefix, "bin", "tool.alias"))
            hardlink(tool_path, joinpath(prefix, "target", "bin", "tool"))

            scan = scan_files(prefix, target_platform, [LibraryProduct("libplus", :libplus)])
            result = AuditResult(scan)
            ensure_sonames!(result)
            resolve_dynamic_links!(result, AuditInfo())
            rpaths_consistent!(result, AuditInfo())
            @test success(result.pass_results)

            # Every name gets the RPATHs that every name needs
            origin = Sys.isapple(target_platform) ? "@loader_path" : "\$ORIGIN"
            for name in ("bin/tool", "bin/tool.alias", "target/bin/tool")
                readmeta(joinpath(prefix, name)) do ohs
                    @test Set(rpaths(RPath(only(ohs)))) == Set(["$(origin)/../lib", "$(origin)/../../lib"])
                end
                # ... and the scan's handles were refreshed
                @test Set(rpaths(RPath(scan.binary_objects[name]))) == Set(["$(origin)/../lib", "$(origin)/../../lib"])
            end
        end
    end
end

@testset "own libraries are never system dependencies" begin
    # `libgcc_s` is on the system-library list, but a JLL such as
    # CompilerSupportLibraries ships it itself.  A library we ship is a real
    # dependency edge, not a system dependency, however much it looks like one.
    target_platform = Platform("x86_64", "linux")
    platform = CrossPlatform(BBHostPlatform() => target_platform)
    toolchain = CToolchain(platform; use_ccache=false)
    libplus_c_path = joinpath(dirname(@__DIR__), "source", "libplus.c")
    libmult_c_path = joinpath(dirname(@__DIR__), "source", "libmult.c")
    libmult_soname = versioned_shlib("libmult", 2, target_platform)

    mktempdir() do prefix
        libdir = joinpath(prefix, "lib")
        mkpath(libdir)
        with_toolchains([toolchain]) do _, env
            # Ship a library that looks, by SONAME, exactly like a system library
            run(setenv(`$(env["CC"]) -o $(joinpath(libdir, "libgcc_s.so.1")) -shared $(libplus_c_path) -Wl,-soname,libgcc_s.so.1`, env))
            run(setenv(`$(env["CC"]) -o $(joinpath(libdir, libmult_soname)) -shared $(libmult_c_path) -L $(libdir) -l:libgcc_s.so.1 $(soname_flag(target_platform, libmult_soname))`, env))
        end

        scan = scan_files(prefix, target_platform, [
            LibraryProduct("lib/libgcc_s.so.1", :libgcc_s),
            LibraryProduct("libmult", :libmult),
        ])
        result = AuditResult(scan)
        ensure_sonames!(result)
        jll_lib_products = resolve_dynamic_links!(result, AuditInfo()).jll_lib_products
        @test success(result.pass_results)
        libmult = only(p for p in jll_lib_products if p.varname == :libmult)
        # The edge is recorded as a real dependency...
        @test JLLLibraryDep(nothing, :libgcc_s) ∈ libmult.deps
        # ... and is *not* reported as a system library
        @test "gcc_s" ∉ libmult.system_deps
        # The C runtime is still a system dependency
        @test "c" ∈ libmult.system_deps

        # ... and the RPATH locates the shipped library
        rpaths_consistent!(result, AuditInfo())
        @test success(result.pass_results)
        readmeta(joinpath(libdir, libmult_soname)) do ohs
            @test rpaths(RPath(only(ohs))) == ["\$ORIGIN"]
        end
    end
end

@testset "shipped libraries named like macOS system libraries get RPATHs" begin
    # macOS has a `libgcc_s.1.1.dylib`, but so does CompilerSupportLibraries_jll.  An
    # executable in `bin` linked against a shipped copy must be able to find it in `lib`.
    target_platform = Platform("aarch64", "macos"; os_version=v"20")
    platform = CrossPlatform(BBHostPlatform() => target_platform)
    toolchain = CToolchain(platform; use_ccache=false)
    libplus_c_path = joinpath(dirname(@__DIR__), "source", "libplus.c")

    mktempdir() do prefix
        libdir = joinpath(prefix, "lib")
        bindir = joinpath(prefix, "bin")
        mkpath(libdir)
        mkpath(bindir)
        main_c_path = joinpath(prefix, "main.c")
        write(main_c_path, "int plus(int, int);\nint main() { return plus(1, -1); }\n")
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -o $(joinpath(libdir, "libgcc_s.1.1.dylib")) -shared $(libplus_c_path) -Wl,-install_name,@rpath/libgcc_s.1.1.dylib`, env))
            run(setenv(`$(env["CC"]) -o $(joinpath(bindir, "tool")) $(main_c_path) $(joinpath(libdir, "libgcc_s.1.1.dylib"))`, env))
        end
        rm(main_c_path)

        scan = scan_files(prefix, target_platform, [LibraryProduct("libgcc_s", :libgcc_s)])
        result = AuditResult(scan)
        ensure_sonames!(result)
        resolve_dynamic_links!(result, AuditInfo())
        rpaths_consistent!(result, AuditInfo())
        @test success(result.pass_results)
        readmeta(joinpath(bindir, "tool")) do ohs
            @test rpaths(RPath(only(ohs))) == ["@loader_path/../lib"]
        end
    end
end

@testset "re-exported and weak dylibs are relinked and found" begin
    # Like GCC's `libgcc_s.1.dylib`, a stub that re-exports `libgcc_s.1.1.dylib`, recorded
    # by its in-sandbox path as a library linked with `-install_name \$(libdir)/...` is.
    target_platform = Platform("x86_64", "macos"; os_version=v"14")
    toolchain = CToolchain(CrossPlatform(BBHostPlatform() => target_platform); use_ccache=false)
    libplus_c_path = joinpath(dirname(@__DIR__), "source", "libplus.c")
    libmult_c_path = joinpath(dirname(@__DIR__), "source", "libmult.c")

    mktempdir() do prefix
        prefix = realpath(prefix)
        alias = "/workspace/destdir/target-$(triplet(target_platform))"
        libdir = joinpath(prefix, "lib")
        mkpath(libdir)
        stub_path = joinpath(libdir, "libstub.1.dylib")
        with_toolchains([toolchain]) do _, env
            for name in ("libgcc_s.1.1", "libweak.1")
                run(setenv(`$(env["CC"]) -o $(libdir)/$(name).dylib -shared $(libplus_c_path) -Wl,-install_name,$(alias)/lib/$(name).dylib`, env))
            end
            run(setenv(`$(env["CC"]) -o $(libdir)/libgone.1.dylib -shared $(libplus_c_path) -Wl,-install_name,@rpath/libgone.1.dylib`, env))
            run(setenv(`$(env["CC"]) -o $(stub_path) -shared $(libmult_c_path) -Wl,-install_name,@rpath/libstub.1.dylib -Wl,-reexport_library,$(libdir)/libgcc_s.1.1.dylib -Wl,-weak_library,$(libdir)/libweak.1.dylib -Wl,-weak_library,$(libdir)/libgone.1.dylib`, env))
        end
        # A weak dependency that isn't shipped
        rm(joinpath(libdir, "libgone.1.dylib"))
        deps_of(p) = readmeta(ohs -> BinaryBuilderAuditor.dependency_names(only(ohs)), p)
        # ObjectFile's `DynamicLinks` sees only `LC_LOAD_DYLIB`s
        @test "$(alias)/lib/libweak.1.dylib" ∉ readmeta(ohs -> [path(dl) for dl in DynamicLinks(only(ohs))], stub_path)
        @test deps_of(stub_path) ⊇ ["$(alias)/lib/libgcc_s.1.1.dylib", "$(alias)/lib/libweak.1.dylib"]
        @test readmeta(ohs -> BinaryBuilderAuditor.dependency_names(only(ohs); weak=false), stub_path) ⊉ ["$(alias)/lib/libweak.1.dylib"]

        scan = scan_files(prefix, target_platform, [LibraryProduct("lib/libstub", :libstub), LibraryProduct("lib/libgcc_s", :libgcc_s)])
        result = AuditResult(scan)
        ensure_sonames!(result)
        relink_absolute_dependencies!(result; prefix_alias=alias)
        resolve_dynamic_links!(result, AuditInfo())
        rpaths_consistent!(result, AuditInfo())
        @test success(result.pass_results)
        @test sort(deps_of(stub_path)) == ["/usr/lib/libSystem.B.dylib", "@rpath/libgcc_s.1.1.dylib", "@rpath/libgone.1.dylib", "@rpath/libweak.1.dylib"]
        @test readmeta(ohs -> rpaths(RPath(only(ohs))), stub_path) == ["@loader_path"]
        # Weak dependencies are not required, so they aren't the JLL library's
        libstub = only(p for p in result.jll_lib_products if p.varname == :libstub)
        @test libstub.deps == [JLLLibraryDep(nothing, :libgcc_s)]
    end
end

@testset "macOS libiconv is not a system library" begin
    # Packages get `libiconv.2.dylib` from Libiconv_jll.  A library that links the
    # system's (`/usr/lib/libiconv.2.dylib`) fails to resolve unless the build declares
    # it in `extra_system_libraries`.
    target_platform = Platform("aarch64", "macos"; os_version=v"20")
    platform = CrossPlatform(BBHostPlatform() => target_platform)
    toolchain = CToolchain(platform; use_ccache=false)

    mktempdir() do prefix
        libdir = joinpath(prefix, "lib")
        mkpath(libdir)
        src_path = joinpath(prefix, "conv.c")
        write(src_path, "#include <iconv.h>\nint conv_ok(void) { iconv_t cd = iconv_open(\"UTF-8\", \"UTF-16\"); return cd != (iconv_t)-1; }\n")
        with_toolchains([toolchain]) do _, env
            run(setenv(`$(env["CC"]) -o $(joinpath(libdir, "libconv.dylib")) -shared $(src_path) -Wl,-install_name,@rpath/libconv.dylib -liconv`, env))
        end
        rm(src_path)
        readmeta(joinpath(libdir, "libconv.dylib")) do ohs
            @test "/usr/lib/libiconv.2.dylib" in [path(dl) for dl in DynamicLinks(only(ohs))]
        end

        products = [LibraryProduct("libconv", :libconv)]
        for (extra, ok) in ((String[], false), (["libiconv.2.dylib"], true))
            scan = scan_files(prefix, target_platform, products)
            result = AuditResult(scan)
            resolve_dynamic_links!(result, AuditInfo(); extra_system_libraries = extra)
            @test success(result.pass_results) == ok
        end
    end
end

@testset "normalize_rpaths" begin
    using BinaryBuilderAuditor: normalize_rpaths
    linux = Platform("x86_64", "linux")
    macos = Platform("aarch64", "macos")
    prefix = "/tmp/extract"
    alias = "/workspace/destdir/target-x86_64-linux-gnu"

    # Absolute paths into the prefix, by its real path or by its in-sandbox alias, become relative
    @test normalize_rpaths(["$(alias)/lib", "\$ORIGIN"], linux, prefix, "lib/libfoo.so"; prefix_alias=alias) == ["\$ORIGIN"]
    @test normalize_rpaths(["$(alias)/lib/plus"], linux, prefix, "bin/foo"; prefix_alias=alias) == ["\$ORIGIN/../lib/plus"]
    @test normalize_rpaths(["$(prefix)/lib"], linux, prefix, "bin/foo"; prefix_alias=alias) == ["\$ORIGIN/../lib"]
    @test normalize_rpaths(["$(alias)/lib"], macos, prefix, "lib/libfoo.dylib"; prefix_alias=alias) == ["@loader_path"]

    # Paths outside the prefix, including ones that merely share a string prefix, are left alone
    @test normalize_rpaths(["/usr/lib", "$(alias)-other/lib"], linux, prefix, "lib/libfoo.so"; prefix_alias=alias) == ["/usr/lib", "$(alias)-other/lib"]
    @test normalize_rpaths(["$(alias)/lib"], linux, prefix, "lib/libfoo.so") == ["$(alias)/lib"]

    # Relative entries are anchored at the origin, and empty ones dropped
    @test normalize_rpaths(["", "lib", "./lib"], linux, prefix, "libfoo.so") == ["\$ORIGIN/lib"]
end
