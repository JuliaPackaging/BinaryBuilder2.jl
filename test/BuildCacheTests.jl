using Test, Pkg, BinaryBuilder2, SHA, MultiHashParsing, Patchelf_jll
using BinaryBuilder2: load_cache, save_cache, prune!, export_archive, import_archives
using BinaryBuilder2: load_build_entries!, load_extract_entries!
using BinaryBuilder2: BuildCacheBuildEntry, BuildCacheExtractEntry, Universe, export_source_records, export_dependency_versions
using JLLGenerator, TOML
import FileWatching
using BinaryBuilder2.BinaryBuilderAuditor: RuntimeRequirement, RuntimeRequirements

@testset "BuildCache" begin
    archive_dir = mktempdir()
    mktempdir() do cache_dir
        # It's not normal to store the artifacts alongside the cache database,
        # but for testing it's fine so we don't have to make more tempdirs.
        bc = BuildCache(; cache_dir, artifacts_dir=cache_dir)

        function make_hashdir(name)
            hash = Pkg.Artifacts.with_artifacts_directory(cache_dir) do
                Pkg.Artifacts.create_artifact() do artifact_dir
                    open(joinpath(artifact_dir, name); write=true) do io
                        println(io, name)
                    end
                end
            end
            return SHA1Hash(hash)
        end

        build1_hash = SHA1Hash(sha1("build1"))
        build2_hash = SHA1Hash(sha1("build2"))
        extract1_hash = SHA1Hash(sha1("extract1"))
        extract2_hash = SHA1Hash(sha1("extract2"))
        artifact1_hash = make_hashdir("artifact1")
        artifact2_hash = make_hashdir("artifact2")
        build_log1_hash = make_hashdir("build_log1")
        build_log2_hash = make_hashdir("build_log2")
        extract_log1_hash = make_hashdir("extract_log1")
        extract_log2_hash = make_hashdir("extract_log2")
        static2_hash = make_hashdir("static2")
        build_env1 = Dict("1" => "1")
        build_env2 = Dict("2" => "2")
        extract1_jlp = [JLLLibraryProduct(:libfoo, "lib/libfoo.1.dylib", [], [], flags = [:RTLD_LAZY, :RTLD_DEEPBIND])]
        extract2_jlp = AbstractJLLProduct[
            JLLLibraryProduct(:libfoo, "lib/libfoo.2.dylib", [], [], flags = [:RTLD_LAZY, :RTLD_DEEPBIND]),
            JLLStaticLibraryProduct(:libfoo_a, "lib/libfoo.a"; system_deps = ["m"], component = "static"),
        ]
        extract1_reqs = RuntimeRequirements()
        extract1_reqs.libstdcxx = RuntimeRequirement(v"6.0.32", "lib/libfoo.1.dylib", "GLIBCXX_3.4.32")
        extract1_reqs.unknown_libstdcxx = [RuntimeRequirement("GLIBCXX_3.4.99", "lib/libfoo.1.dylib", "libstdc++.so.6")]
        extract1_reqs.libgfortran = [RuntimeRequirement(5, "lib/libfoo.1.dylib", "libgfortran.so.5")]
        extract2_reqs = RuntimeRequirements()

        # build1 records its sources and dependency versions, build2 is an entry stored without them
        build1_sources = [
            JLLSourceRecord("https://example.com/foo-1.0.tar.gz", SHA1Hash(sha1("foo_tree"))),
            JLLSourceRecord("https://example.com/foo.git", SHA1Hash(sha1("foo_commit"))),
        ]
        build1_dep_versions = Dict("Zlib_jll" => v"1.3.1+2", "Bar_jll" => v"0.4.2")
        put!(bc, build1_hash, extract1_hash, build_log1_hash, build_env1, artifact1_hash, extract_log1_hash, extract1_jlp, extract1_reqs;
             source_records=build1_sources, dependency_versions=build1_dep_versions)
        put!(bc, build2_hash, extract2_hash, build_log2_hash, build_env2, artifact2_hash, extract_log2_hash, extract2_jlp, extract2_reqs;
             components = Dict("static" => static2_hash))

        function probe_buildcache(bc)
            @test haskey(bc, build1_hash, extract1_hash)
            b1, e1 = get(bc, build1_hash, extract1_hash)
            @test b1.log_artifact == build_log1_hash
            @test b1.env == build_env1
            @test b1.source_records == build1_sources
            @test b1.dependency_versions == build1_dep_versions
            @test e1.artifact == artifact1_hash
            @test e1.log_artifact == extract_log1_hash
            @test e1.jll_lib_products == extract1_jlp
            @test e1.runtime_requirements == extract1_reqs
            @test isempty(e1.components)

            @test haskey(bc, build2_hash, extract2_hash)
            b2, e2 = get(bc, build2_hash, extract2_hash)
            @test b2.log_artifact == build_log2_hash
            @test b2.env == build_env2
            @test b2.source_records === nothing
            @test b2.dependency_versions === nothing
            @test e2.artifact == artifact2_hash
            @test e2.log_artifact == extract_log2_hash
            @test e2.jll_lib_products == extract2_jlp
            @test e2.runtime_requirements == extract2_reqs
            @test e2.components == Dict("static" => static2_hash)
        end
        probe_buildcache(bc)

        # Test load/save
        patchelf_artifact_hash = SHA1Hash(basename(dirname(dirname(Patchelf_jll.patchelf_path))))
        patchelf_build_hash = SHA1Hash(sha1("patchelf_build"))
        patchelf_extract_hash = SHA1Hash(sha1("patchelf_extract"))
        patchelf_build_entry = BuildCacheBuildEntry(
            SHA1Hash(sha1("patchelf_build_log")),
            Dict("foo" => "bar"),
        )
        patchelf_extract_entry = BuildCacheExtractEntry(
            patchelf_artifact_hash,
            SHA1Hash(sha1("patchelf_extract_log")),
            # Include a static archive entry so that `load_cache()` exercises the
            # linkage-dispatched deserialization of `jll_lib_products`.
            AbstractJLLProduct[JLLStaticLibraryProduct(:libpatchelf_a, "lib/libpatchelf.a"; system_deps = ["c"])],
            RuntimeRequirements(),
        )
        put!(bc, patchelf_build_hash, patchelf_extract_hash, patchelf_build_entry, patchelf_extract_entry)
        save_cache(bc)
        @test isfile(joinpath(cache_dir, "build_entries.db"))
        @test isfile(joinpath(cache_dir, "extract_entries.db"))
        # `save_cache()` writes each file through a temporary file that it then moves into place
        @test sort(filter(f -> isfile(joinpath(cache_dir, f)), readdir(cache_dir))) == ["artifacts_dir", "build_entries.db", "extract_entries.db"]

        # Also export buildcache entries:
        export_archive(bc, build1_hash, extract1_hash, archive_dir)
        export_archive(bc, build2_hash, extract2_hash, archive_dir)
        @test isfile(joinpath(archive_dir, "$(build1_hash).sources.toml"))
        @test !isfile(joinpath(archive_dir, "$(build2_hash).sources.toml"))

        bc2 = load_cache(cache_dir)
        probe_buildcache(bc2)

        # Test prune!() gets rid of any mappings that do not have an actual artifact on-disk
        # These artifacts don't actually exist, so we create a fake depot that contains only those
        # artifacts so that the "patchelf" cache entry doesn't get pruned.
        mkpath(joinpath(cache_dir, bytes2hex(patchelf_build_entry.log_artifact)))
        mkpath(joinpath(cache_dir, bytes2hex(patchelf_extract_entry.log_artifact)))
        mkpath(joinpath(cache_dir, bytes2hex(patchelf_extract_entry.artifact)))
        rm(joinpath(cache_dir, bytes2hex(artifact1_hash)); recursive=true)
        rm(joinpath(cache_dir, bytes2hex(artifact2_hash)); recursive=true)
        # Also drop build1's log so that its build entry is pruned, while build2's survives.
        rm(joinpath(cache_dir, bytes2hex(build_log1_hash)); recursive=true)

        # prune!() also removes the aux files of pruned entries (and anything that
        # isn't named after a cache hash) from `cache_dir`, but nothing else.
        env_path(h) = joinpath(cache_dir, "envs", "$(bytes2hex(h)).env")
        jlp_path(h) = joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h)).jlp")
        @test all(isfile, env_path.([build1_hash, build2_hash, patchelf_build_hash]))
        @test all(isfile, jlp_path.([extract1_hash, extract2_hash, patchelf_extract_hash]))
        src_path(h) = joinpath(cache_dir, "sources", "$(bytes2hex(h)).toml")
        @test isfile(src_path(build1_hash))
        # build2 was stored without source records; give it a sources file so we can
        # check that the sources of a surviving entry are kept.
        export_source_records(build1_sources, src_path(build2_hash))
        touch(joinpath(cache_dir, "envs", "not_a_hash.env"))
        touch(joinpath(cache_dir, "sources", "not_a_hash.toml"))
        touch(joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(patchelf_extract_hash)).txt"))

        # Populate the working directory with lookalike files that must survive.
        cwd_dir = mktempdir()
        cwd_files = [
            joinpath(cwd_dir, "envs", "$(bytes2hex(build1_hash)).env"),
            joinpath(cwd_dir, "envs", "not_a_hash.env"),
            joinpath(cwd_dir, "jll_lib_products", "$(bytes2hex(extract1_hash)).jlp"),
            joinpath(cwd_dir, "sources", "$(bytes2hex(build1_hash)).toml"),
        ]
        for f in cwd_files
            mkpath(dirname(f))
            touch(f)
        end

        cd(cwd_dir) do
            prune!(bc2)
        end
        @test all(isfile, cwd_files)
        rm(cwd_dir; recursive=true)

        @test !isfile(env_path(build1_hash))
        @test isfile(env_path(build2_hash))
        @test isfile(env_path(patchelf_build_hash))
        @test !isfile(jlp_path(extract1_hash))
        @test !isfile(jlp_path(extract2_hash))
        @test isfile(jlp_path(patchelf_extract_hash))
        @test sort(readdir(joinpath(cache_dir, "envs"))) == sort(["$(bytes2hex(h)).env" for h in (build2_hash, patchelf_build_hash)])
        @test readdir(joinpath(cache_dir, "jll_lib_products")) == ["$(bytes2hex(patchelf_extract_hash)).jlp"]
        @test readdir(joinpath(cache_dir, "sources")) == ["$(bytes2hex(build2_hash)).toml"]

        @test !haskey(bc2, build1_hash, extract1_hash)
        @test !haskey(bc2, build2_hash, extract2_hash)
        @test !haskey(bc2, build1_hash, extract2_hash)
        @test !haskey(bc2, build2_hash, extract1_hash)
        @test !haskey(bc2.build_entries, build1_hash)
        @test haskey(bc2.build_entries, build2_hash)
        @test get(bc2, patchelf_build_hash, patchelf_extract_hash) == (patchelf_build_entry, patchelf_extract_entry)

        # Wipe out our cache_dir, create an empty bc3, then import from the archive directory
        for file in readdir(cache_dir; join=true)
            rm(file; force=true, recursive=true)
        end
        bc3 = BuildCache(; cache_dir, artifacts_dir=cache_dir)

        import_archives(bc3, archive_dir)
        probe_buildcache(bc3)

        # An extraction that can't be imported is skipped with a warning that says why
        missing_artifact = "$(build1_hash)-$(extract1_hash)-artifact.tar.zst"
        rm(joinpath(archive_dir, missing_artifact))
        bc4 = BuildCache(; cache_dir=joinpath(cache_dir, "bc4"), artifacts_dir=cache_dir)
        logs, _ = Test.collect_test_logs(() -> import_archives(bc4, archive_dir))
        warning = only(filter(l -> l.level == Base.CoreLogging.Warn, logs))
        @test occursin(missing_artifact, sprint(showerror, warning.kwargs[:exception]))
        @test !haskey(bc4, build1_hash, extract1_hash)
        @test haskey(bc4, build2_hash, extract2_hash)
    end
end

@testset "load_build_entries!" begin
    using BinaryBuilder2: serialize_env_block

    mktempdir() do cache_dir
        mkpath(joinpath(cache_dir, "envs"))

        h1 = SHA1Hash(sha1("build1"))
        h2 = SHA1Hash(sha1("build2"))
        log1 = SHA1Hash(sha1("log1"))
        log2 = SHA1Hash(sha1("log2"))
        env1 = Dict("A" => "1", "B" => "2")
        env2 = Dict("X" => "y")

        # Write env files
        write(joinpath(cache_dir, "envs", "$(bytes2hex(h1)).env"), serialize_env_block(env1))
        write(joinpath(cache_dir, "envs", "$(bytes2hex(h2)).env"), serialize_env_block(env2))

        # Write a valid build_entries.db
        db = joinpath(cache_dir, "build_entries.db")
        write(db, "$(bytes2hex(h1)) $(bytes2hex(log1))\n$(bytes2hex(h2)) $(bytes2hex(log2))\n")

        entries = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries, cache_dir)
        @test length(entries) == 2
        @test entries[h1] == BuildCacheBuildEntry(log1, env1)
        @test entries[h2] == BuildCacheBuildEntry(log2, env2)

        # Source records are picked up when present
        records = [JLLSourceRecord("https://example.com/foo.tar.gz", SHA1Hash(sha1("tree")))]
        mkpath(joinpath(cache_dir, "sources"))
        export_source_records(records, joinpath(cache_dir, "sources", "$(bytes2hex(h1)).toml"))
        entries_with_sources = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries_with_sources, cache_dir)
        @test entries_with_sources[h1] == BuildCacheBuildEntry(log1, env1, records)
        @test entries_with_sources[h2].source_records === nothing
        rm(joinpath(cache_dir, "sources"); recursive=true)

        # So are dependency versions
        dep_versions = Dict("Zlib_jll" => v"1.3.1+2")
        mkpath(joinpath(cache_dir, "dependency_versions"))
        export_dependency_versions(dep_versions, joinpath(cache_dir, "dependency_versions", "$(bytes2hex(h1)).toml"))
        entries_with_versions = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries_with_versions, cache_dir)
        @test entries_with_versions[h1] == BuildCacheBuildEntry(log1, env1, nothing, dep_versions)
        @test entries_with_versions[h2].dependency_versions === nothing
        rm(joinpath(cache_dir, "dependency_versions"); recursive=true)

        # Missing .env file → entry skipped
        rm(joinpath(cache_dir, "envs", "$(bytes2hex(h2)).env"))
        entries2 = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries2, cache_dir)
        @test haskey(entries2, h1)
        @test !haskey(entries2, h2)

        # Malformed hash line → entry skipped
        write(db, "$(bytes2hex(h1)) $(bytes2hex(log1))\nnotahash notahash\n")
        write(joinpath(cache_dir, "envs", "$(bytes2hex(h2)).env"), serialize_env_block(env2))
        entries3 = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries3, cache_dir)
        @test length(entries3) == 1
        @test haskey(entries3, h1)

        # A line with NUL bytes (as left behind by a torn concurrent write) → entry skipped
        write(db, "\0"^64 * "$(bytes2hex(h2)) $(bytes2hex(log2))\n$(bytes2hex(h1)) $(bytes2hex(log1))\n")
        entries_nul = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries_nul, cache_dir)
        @test collect(keys(entries_nul)) == [h1]

        # Missing db file → empty result, no error
        rm(db)
        entries4 = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(entries4, cache_dir)
        @test isempty(entries4)

        # Pre-existing entries in the dict are preserved (merge semantics)
        write(db, "$(bytes2hex(h1)) $(bytes2hex(log1))\n")
        existing_entry = BuildCacheBuildEntry(SHA1Hash(sha1("other")), Dict("Z" => "z"))
        entries5 = Dict{SHA1Hash,BuildCacheBuildEntry}(h2 => existing_entry)
        load_build_entries!(entries5, cache_dir)
        @test haskey(entries5, h1)
        @test entries5[h2] === existing_entry
    end
end

@testset "load_extract_entries!" begin
    using BinaryBuilder2: export_jll_lib_products

    mktempdir() do cache_dir
        mkpath(joinpath(cache_dir, "jll_lib_products"))

        h1 = SHA1Hash(sha1("extract1"))
        h2 = SHA1Hash(sha1("extract2"))
        art1 = SHA1Hash(sha1("artifact1"))
        art2 = SHA1Hash(sha1("artifact2"))
        log1 = SHA1Hash(sha1("extlog1"))
        log2 = SHA1Hash(sha1("extlog2"))
        jlp1 = [JLLLibraryProduct(:libfoo, "lib/libfoo.so", [], [], flags=[:RTLD_LAZY])]
        jlp2 = JLLLibraryProduct[]
        reqs1 = RuntimeRequirements()
        reqs1.glibc = RuntimeRequirement(v"2.17", "lib/libfoo.so", "GLIBC_2.17")
        reqs2 = RuntimeRequirements()

        # Write .jlp files
        export_jll_lib_products(jlp1, reqs1, joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h1)).jlp"))
        export_jll_lib_products(jlp2, reqs2, joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h2)).jlp"))

        # Write a valid extract_entries.db
        db = joinpath(cache_dir, "extract_entries.db")
        write(db, "$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1))\n$(bytes2hex(h2)) $(bytes2hex(art2)) $(bytes2hex(log2))\n")

        entries = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries, cache_dir)
        @test length(entries) == 2
        @test entries[h1] == BuildCacheExtractEntry(art1, log1, jlp1, reqs1)
        @test entries[h2] == BuildCacheExtractEntry(art2, log2, jlp2, reqs2)

        # A .jlp without runtime requirements → entry skipped
        open(joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h2)).jlp"); write=true) do io
            TOML.print(io, Dict("jll_lib_products" => []))
        end
        entries_noreqs = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries_noreqs, cache_dir)
        @test haskey(entries_noreqs, h1)
        @test !haskey(entries_noreqs, h2)

        # Components are loaded from the columns after the log artifact
        static1 = SHA1Hash(sha1("static1"))
        write(db, "$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1)) static=$(bytes2hex(static1))\n")
        entries_static = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries_static, cache_dir)
        @test entries_static[h1] == BuildCacheExtractEntry(art1, log1, jlp1, reqs1, Dict("static" => static1))

        # A malformed component → entry skipped
        write(db, "$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1)) $(bytes2hex(static1))\n")
        entries_malformed = Dict{SHA1Hash,BuildCacheExtractEntry}()
        @test_logs (:warn, r"Skipping malformed line") load_extract_entries!(entries_malformed, cache_dir)
        @test isempty(entries_malformed)
        write(db, "$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1))\n$(bytes2hex(h2)) $(bytes2hex(art2)) $(bytes2hex(log2))\n")

        # Missing .jlp file → entry skipped
        rm(joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h2)).jlp"))
        entries2 = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries2, cache_dir)
        @test haskey(entries2, h1)
        @test !haskey(entries2, h2)

        # Malformed TOML in .jlp → entry skipped
        write(joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h2)).jlp"), "not valid toml [[[")
        entries3 = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries3, cache_dir)
        @test haskey(entries3, h1)
        @test !haskey(entries3, h2)

        # Malformed hash line → entry skipped
        write(db, "$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1))\nnotahash notahash notahash\n")
        export_jll_lib_products(jlp2, reqs2, joinpath(cache_dir, "jll_lib_products", "$(bytes2hex(h2)).jlp"))
        entries4 = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries4, cache_dir)
        @test length(entries4) == 1
        @test haskey(entries4, h1)

        # A line with NUL bytes (as left behind by a torn concurrent write) → entry skipped
        write(db, "\0"^64 * "$(bytes2hex(h2)) $(bytes2hex(art2)) $(bytes2hex(log2))\n$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1))\n")
        entries_nul = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries_nul, cache_dir)
        @test collect(keys(entries_nul)) == [h1]

        # Missing db file → empty result, no error
        rm(db)
        entries5 = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(entries5, cache_dir)
        @test isempty(entries5)

        # Pre-existing entries in the dict are preserved (merge semantics)
        write(db, "$(bytes2hex(h1)) $(bytes2hex(art1)) $(bytes2hex(log1))\n")
        existing_entry = BuildCacheExtractEntry(SHA1Hash(sha1("other")), SHA1Hash(sha1("otherlog")), jlp2, reqs2)
        entries6 = Dict{SHA1Hash,BuildCacheExtractEntry}(h2 => existing_entry)
        load_extract_entries!(entries6, cache_dir)
        @test haskey(entries6, h1)
        @test entries6[h2] === existing_entry
    end
end

@testset "concurrent save_cache" begin
    # Several `BuildCache`s that share a `cache_dir` and save at the same time all keep
    # their entries, and leave no staging or lock files behind.
    mktempdir() do cache_dir
        n = 8
        caches = map(1:n) do i
            bc = BuildCache(; cache_dir, artifacts_dir=cache_dir)
            put!(bc, SHA1Hash(sha1("build$(i)")), SHA1Hash(sha1("extract$(i)")),
                 SHA1Hash(sha1("build_log$(i)")), Dict("i" => string(i)),
                 SHA1Hash(sha1("artifact$(i)")), SHA1Hash(sha1("extract_log$(i)")),
                 AbstractJLLProduct[], RuntimeRequirements())
            bc
        end
        @sync for bc in caches
            Threads.@spawn save_cache(bc)
        end

        build_entries = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(build_entries, cache_dir)
        @test sort(collect(keys(build_entries))) == sort([SHA1Hash(sha1("build$(i)")) for i in 1:n])
        extract_entries = Dict{SHA1Hash,BuildCacheExtractEntry}()
        load_extract_entries!(extract_entries, cache_dir)
        @test length(extract_entries) == n
        @test sort(readdir(cache_dir)) == ["artifacts_dir", "build_entries.db", "dependency_versions", "envs", "extract_entries.db", "jll_lib_products", "sources"]

        # `save_cache()` waits for the lock that another saving process holds
        bc = BuildCache(; cache_dir, artifacts_dir=cache_dir)
        put!(bc, SHA1Hash(sha1("build_late")), SHA1Hash(sha1("extract_late")),
             SHA1Hash(sha1("build_log_late")), Dict("late" => "1"),
             SHA1Hash(sha1("artifact_late")), SHA1Hash(sha1("extract_log_late")),
             AbstractJLLProduct[], RuntimeRequirements())
        lock = FileWatching.Pidfile.mkpidlock(joinpath(cache_dir, "save_cache.lock"))
        t = Threads.@spawn save_cache(bc)
        sleep(2)
        @test !istaskdone(t)
        close(lock)
        wait(t)
        build_entries = Dict{SHA1Hash,BuildCacheBuildEntry}()
        load_build_entries!(build_entries, cache_dir)
        @test length(build_entries) == n + 1
        @test haskey(build_entries, SHA1Hash(sha1("build_late")))
    end
end
