using BinaryBuilderPlatformExtensions, Artifacts, Test

@testset "WASI Preview 1" begin
    profile = (wasm_eh="standard", wasm_features="base1", wasi_libc="jl1")
    platforms = wasi_platforms(; profile...)
    @test length(platforms) == 2
    for (p, bits) in zip(platforms, (32, 64))
        target = "wasm$(bits)-wasip1"
        cp = CrossPlatform(Platform("x86_64", "linux"), p)
        @test nbits(cp) == bits
        @test proc_family(cp) == "wasm"
        @test exeext(cp) == ".wasm"
        @test isnothing(dlext(cp))
        @test gcc_target_triplet(cp) == target
        @test gcc_target_triplet(gcc_platform(p)) == target
        binding = Dict{String,Any}()
        Artifacts.pack_platform!(binding, p)
        @test binding == Dict("arch" => "wasm$bits", "os" => "wasi", "wasi_preview" => "p1",
                              "wasm_eh" => "standard", "wasm_features" => "base1", "wasi_libc" => "jl1")
        @test Artifacts.unpack_platform(binding, "libpng", "") == p
    end
    @test !platforms_match(platforms...)
    legacy = wasi_platforms(; profile..., wasm_eh="legacy")
    @test !platforms_match(first(platforms), first(legacy))
    @test gcc_target_triplet(first(platforms)) == gcc_target_triplet(first(legacy))
    linux = Platform("x86_64", "linux")
    @test gcc_target_triplet(linux) == "x86_64-linux-gnu"
    @test (nbits(linux), proc_family(linux), exeext(linux), dlext(linux)) == (64, "intel", "", ".so")
    @test_throws ArgumentError wasi_platforms(; profile..., wasi_libc="")
    @test_throws ArgumentError gcc_target_triplet(Platform("wasm32", "wasi"))
    @test_throws ArgumentError gcc_target_triplet(Platform("wasm64", "wasi"; wasi_preview="p2"))
    @test_throws ArgumentError gcc_target_triplet(Platform("x86_64", "wasi"; wasi_preview="p1"))
end
