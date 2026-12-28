using Test, BinaryBuilder2, BinaryBuilderGitUtils
using Base.ScopedValues: with
using BinaryBuilder2: GitHubError, gh_cache, gh_command, http_status, try_gh, checked_gh, with_gh_token
using BinaryBuilder2: ensure_gh_authenticated, gh_deploy_obstacle, gh_push_obstacle, gh_repo_exists
using BinaryBuilder2: gh_open_pr, gh_create_release
using BinaryBuilderGitUtils: access_tokens

# None of these tests talk to GitHub: `gh` is replaced by a shell script that logs its
# arguments, then runs `body`, and the tokens are made up.
const fake_token = "ghp_" * "x"^36
const rate_limited = "echo 'gh: API rate limit exceeded for user ID 1234. (HTTP 403)' >&2; exit 1"
const not_found = "echo 'gh: Not Found (HTTP 404)' >&2; exit 1"

# Call `f(calls)` with that `gh`, where `calls()` returns the arguments of each invocation.
function with_fake_gh(f::Function, body::String; tokens = Dict("github.com" => Dict("FakeOrg" => fake_token)))
    mktempdir() do dir
        script, log = joinpath(dir, "gh"), joinpath(dir, "calls.log")
        write(script, "#!/bin/sh\necho \"\$*\" >> '$(log)'\n$(body)\n")
        chmod(script, 0o755)
        old_tokens, old_use_gh_auth = access_tokens[], BinaryBuilderGitUtils.use_gh_auth[]
        old_allow = BinaryBuilder2.allow_github_authentication[]
        set_access_tokens!(tokens)
        BinaryBuilder2.allow_github_authentication[] = true
        empty!(gh_cache)
        try
            withenv("GH_TOKEN" => nothing, "GITHUB_TOKEN" => nothing) do
                with(gh_command => () -> `$(script)`) do
                    f(() -> isfile(log) ? readlines(log) : String[])
                end
            end
        finally
            access_tokens[] = old_tokens
            BinaryBuilderGitUtils.use_gh_auth[] = old_use_gh_auth
            BinaryBuilder2.allow_github_authentication[] = old_allow
            empty!(gh_cache)
        end
    end
end

function thrown(f)
    try
        f()
    catch e
        return e
    end
    return nothing
end
message(e) = sprint(showerror, e)

@testset "GitHubError" begin
    with_fake_gh("echo 'gh: bad token $(fake_token) and github_pat_$("y"^30) (HTTP 401)' >&2; exit 4") do _
        with_gh_token("FakeOrg/Repo") do
            err = try_gh(["api", "-X", "POST", "/foo", "-f", "body=secret text"])
            @test err isa GitHubError
            @test http_status(err) == 401
            msg = message(err)
            @test occursin("`gh api -X POST /foo -f body=...` failed (exit 4", msg)
            @test occursin("the `access_tokens` token for 'FakeOrg/Repo'", msg)
            @test occursin("bad token <redacted> and <redacted>", msg)
            @test !occursin(fake_token, msg) && !occursin("yyyy", msg) && !occursin("secret", msg)
            @test thrown(() -> checked_gh(["api", "/foo"])) isa GitHubError
        end
        # Without a configured token, the source is the environment or `gh`'s own login
        @test occursin("`gh`'s stored login", message(try_gh(["api", "/foo"])))
        withenv("GITHUB_TOKEN" => fake_token) do
            @test occursin("the token in `\$GITHUB_TOKEN`", message(try_gh(["api", "/foo"])))
        end
    end
    with_fake_gh("echo hello") do _
        @test try_gh(["api", "/foo"]) == "hello"
    end
end

@testset "ensure_gh_authenticated" begin
    with_fake_gh("echo 'no oauth token found for github.com' >&2; exit 1") do calls
        err = thrown(() -> with_gh_token(ensure_gh_authenticated, "FakeOrg"))
        @test occursin("no oauth token found for github.com", message(err))
        # With a token given, there is no interactive login
        @test calls() == ["auth token"]
    end
end

@testset "gh_deploy_obstacle" begin
    # Every request fails: all of the errors are reported, and asked for again next time
    with_fake_gh(rate_limited) do calls
        obstacle = gh_deploy_obstacle("FakeOrg")
        for endpoint in ("/user", "/user/memberships/orgs/FakeOrg", "/orgs/FakeOrg/repos")
            @test occursin("gh api $(endpoint)", obstacle)
        end
        @test count("API rate limit exceeded", obstacle) == 3
        num_calls = length(calls())
        @test gh_deploy_obstacle("FakeOrg") == obstacle
        @test length(calls()) == 2 * num_calls
    end

    user = "case \"\$2\" in /user) echo jlbuild; exit 0;; "
    # A failed membership query does not matter if the fallback succeeds, and success is cached
    with_fake_gh(user * "/orgs/*) echo true; exit 0;; esac; " * not_found) do calls
        @test gh_deploy_obstacle("FakeOrg") === nothing
        num_calls = length(calls())
        @test gh_deploy_obstacle("FakeOrg") === nothing
        @test length(calls()) == num_calls
    end
    with_fake_gh(user * "/orgs/*) echo false; exit 0;; esac; " * not_found) do _
        obstacle = gh_deploy_obstacle("FakeOrg")
        @test occursin("HTTP 404", obstacle)
        @test occursin("no push access", obstacle)
    end
    with_fake_gh(user * "/user/memberships/*) echo pending; exit 0;; esac; " * not_found) do _
        @test occursin("'pending'", gh_deploy_obstacle("FakeOrg"))
    end
    with_fake_gh(user * "/user/memberships/*) echo active; exit 0;; esac; " * not_found) do _
        @test gh_deploy_obstacle("FakeOrg") === nothing
    end
    with_fake_gh("echo FakeOrg") do _
        @test gh_deploy_obstacle("FakeOrg") === nothing
    end
end

@testset "Repository queries" begin
    with_fake_gh(not_found) do _
        @test !gh_repo_exists("FakeOrg/Repo")
        @test occursin("HTTP 404", gh_push_obstacle("FakeOrg/Repo"))
    end
    with_fake_gh(rate_limited) do _
        # Not knowing whether a repository exists is not the same as it not existing
        @test occursin("API rate limit exceeded", message(thrown(() -> gh_repo_exists("FakeOrg/Repo"))))
        @test occursin("API rate limit exceeded", gh_push_obstacle("FakeOrg/Repo"))
        @test occursin("API rate limit exceeded",
                       message(thrown(() -> gh_open_pr("FakeOrg/Repo", "FakeOrg:branch", "title", "body"))))
    end
    with_fake_gh("echo true") do _
        @test gh_repo_exists("FakeOrg/Repo")
        @test gh_push_obstacle("FakeOrg/Repo") === nothing
    end
    with_fake_gh("echo false") do _
        @test occursin("no push access", gh_push_obstacle("FakeOrg/Repo"))
    end
end

@testset "gh_create_release" begin
    create(files = String[]) = gh_create_release("FakeOrg/Repo", "v1", files)
    with_fake_gh("exit 0") do calls
        create(["foo.tar.gz"])
        @test only(calls()) == "release create --repo FakeOrg/Repo v1 --title v1 --notes  --verify-tag foo.tar.gz"
    end
    # There is no release to delete, so the error of the creation is what matters
    with_fake_gh("[ \"\$2\" = delete ] && { echo 'release not found' >&2; exit 1; }; " * rate_limited) do calls
        err = @test_logs (:warn, r"Unable to create") (:warn, r"Unable to delete") thrown(create)
        @test occursin("API rate limit exceeded", message(err))
        @test length(calls()) == 2
    end
    # The existing release is deleted, after which the creation succeeds
    with_fake_gh("d=\$(dirname \"\$0\"); [ \"\$2\" = delete ] && { touch \"\$d/deleted\"; exit 0; }; " *
                 "[ -e \"\$d/deleted\" ] || { echo 'release already exists' >&2; exit 1; }") do calls
        @test_logs (:warn, r"Unable to create") create()
        @test length(calls()) == 3
    end
end

@testset "Universe deploy target" begin
    auth = "[ \"\$1\" = auth ] && { echo token; exit 0; }; "
    mktempdir() do depot_path
        with_fake_gh(auth * rate_limited) do _
            err = thrown(() -> Universe("gh_errors"; depot_path, deploy_org="FakeOrg"))
            @test err isa ArgumentError
            @test occursin("cannot deploy to user/organization 'FakeOrg'", message(err))
            @test occursin("API rate limit exceeded for user ID 1234", message(err))
        end

        # The organization is fine, but the registry can't be reached
        active = "case \"\$2\" in /user) echo jlbuild; exit 0;; /user/memberships/*) echo active; exit 0;; esac; "
        tokens = Dict("github.com" => fake_token)
        with_fake_gh(auth * active * rate_limited; tokens) do _
            err = thrown(() -> Universe("gh_errors"; depot_path, deploy_org="FakeOrg",
                                        register_url="https://github.com/JuliaRegistries/General"))
            @test err isa ArgumentError
            @test occursin("cannot push to registry 'JuliaRegistries/General'", message(err))
            @test occursin("API rate limit exceeded for user ID 1234", message(err))
        end
    end
end
