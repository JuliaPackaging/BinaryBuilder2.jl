export gcc_platform, gcc_target_triplet, wasi_platforms

"""
    wasi_platforms(; wasm_eh, wasm_features, wasi_libc)

Construct both WASI Preview 1 artifact platforms for a given SDK profile.
Use `gcc_target_triplet` for the short compiler target. Keep the full
platform for artifact bindings. This does not provision a toolchain or
add WASI to the default build matrix.
"""
function wasi_platforms(; wasm_eh::String, wasm_features::String, wasi_libc::String)
    if any(isempty, (wasm_eh, wasm_features, wasi_libc))
        throw(ArgumentError("WASI profile tags must be nonempty"))
    end
    return [Platform(a, "wasi"; wasi_preview="p1", wasm_eh, wasm_features, wasi_libc)
            for a in ("wasm32", "wasm64")]
end

"""
    gcc_platform(p::AbstractPlatform)

Strip out any tags that are not the basic annotations like `libc` and `call_abi`.
"""
function gcc_platform(p::Platform)
    keeps = os(p) == "wasi" ? ("wasi_preview",) : ("libc", "call_abi", "os_version")
    filtered_tags = Dict{Symbol,String}(Symbol(k) => v for (k, v) in tags(p) if k ∈ keeps)
    return Platform(arch(p)::String, os(p)::String; filtered_tags...)
end
gcc_platform(p::CrossPlatform) = CrossPlatform(gcc_platform(p.host), gcc_platform(p.target))
gcc_platform(p::AnyPlatform) = p

"""
    gcc_target_triplet(p::AbstractPlatform)

Return the kind of triplet that gcc would give for the given platform.  For a
`CrossPlatform`, applies to the `target`.
"""
function gcc_target_triplet(target::AbstractPlatform)
    if os(target) == "wasi"
        if arch(target) ∉ ("wasm32", "wasm64") || get(tags(target), "wasi_preview", nothing) != "p1"
            throw(ArgumentError("Expected a wasm32 or wasm64 WASI Preview 1 target"))
        end
        return string(arch(target), "-wasip1")
    end
    triplet_str = triplet(gcc_platform(target))

    # GCC doesn't disambiguate the arm microarchitectures like we do.
    return replace(triplet_str, r"^armv(6|7)l-" => "arm-")
end
gcc_target_triplet(platform::CrossPlatform) = gcc_target_triplet(platform.target)

