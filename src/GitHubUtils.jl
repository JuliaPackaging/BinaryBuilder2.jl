using gh_cli_jll, BinaryBuilderGitUtils
using BinaryBuilderGitUtils: env_gh_token, scrub_token_env, with_token_dir
using Base.ScopedValues

# The token selected by `with_gh_token()`; this is scoped to the task (and the tasks
# it spawns) rather than set in the global `ENV`, where every other `Cmd` would get it.
const gh_token_override = ScopedValue{Union{Nothing,String}}(nothing)

# The token `gh` gets run with; `nothing` means it uses its stored login.
current_gh_token() = something(gh_token_override[], env_gh_token(), Some(nothing))

# Results are cached per-token, since e.g. `gh_user()` depends on which token is active.
# A result for which `cache_if(result)` is false is returned but not cached, so that
# the next call asks again.
const gh_cache::Dict{Tuple{UInt,String},Any} = Dict{Tuple{UInt,String},Any}()
function gh_cache_get!(f::Function, key::AbstractString; cache_if::Function = Returns(true))
    cache_key = (hash(current_gh_token()), String(key))
    if haskey(gh_cache, cache_key)
        return gh_cache[cache_key]
    end
    result = f()
    if cache_if(result)
        gh_cache[cache_key] = result
    end
    return result
end

"""
    with_gh_token(f::Function, owner, repo)
    with_gh_token(f::Function, "owner[/repo]")

Run `f()` with `gh` using the token configured for `github.com/owner/repo` in the
`access_tokens` preference, if any.  Otherwise `f()` runs with the current token.
"""
function with_gh_token(f::Function, owner::AbstractString, repo::Union{Nothing,AbstractString})
    token = access_token("github.com", owner, repo)
    if token === nothing
        return f()
    end
    return with(f, gh_token_override => token)
end
function with_gh_token(f::Function, path::AbstractString)
    parts = split(path, "/"; limit=2)
    return with_gh_token(f, parts[1], get(parts, 2, nothing))
end

"""
    with_gh(f::Function)

Call `f(gh)` with a `gh` command authenticated with the current token (see
`with_gh_token()`).  The token is written into a `gh` config directory that is
created for this call and deleted as soon as `f` returns, so that it is never part of
the `Cmd` itself (which gets printed when it fails), and so that it only sits on the
filesystem while `gh` is running.  Thus, `f` should do nothing more than run `gh`.
"""
function with_gh(f::Function)
    cmd = scrub_token_env(gh())
    token = current_gh_token()
    if token === nothing
        return f(cmd)
    end

    # Writing out the multi-account format (and the config version) keeps `gh` from
    # trying to migrate this config, which needs to query the API for the user name.
    hosts = """
    github.com:
        oauth_token: $(token)
        user: x-access-token
        git_protocol: https
        users:
            x-access-token:
                oauth_token: $(token)
    """
    with_token_dir("hosts.yml" => hosts, "config.yml" => "version: \"1\"\n") do dir
        return f(addenv(cmd, "GH_CONFIG_DIR" => dir))
    end
end

function ensure_gh_authenticated()
    stderr_io = IOBuffer()
    try
        authenticated = with_gh() do gh
            success(pipeline(`$(gh) auth token`; stdout=devnull, stderr=stderr_io))
        end
        if authenticated
            BinaryBuilderGitUtils.use_gh_auth[] = true
            return
        end
    catch
        if String(take!(stderr_io)) != "no oauth token"
            rethrow()
        end
    end

    # A token given through the environment or `access_tokens` can't be fixed by
    # logging in interactively.
    if current_gh_token() !== nothing
        error("GitHub token provided through the environment or `access_tokens` is not valid!")
    end

    # If we fall through here, we must authenticate
    @info("Must authenticate to github, please complete authentication flow")
    with_gh() do gh
        run(`$(gh) auth login`)
    end
    empty!(gh_cache)
    BinaryBuilderGitUtils.use_gh_auth[] = true
end

function gh_logout()
    with_gh() do gh
        run(`$(gh) auth logout`)
    end
    empty!(gh_cache)
end

function gh_user()
    gh_cache_get!("user") do
        with_gh() do gh
            return String(readchomp(`$(gh) api /user --jq .login`))
        end
    end
end

function gh_orgs()
    gh_cache_get!("orgs") do
        with_gh() do gh
            return split(readchomp(`$(gh) org list --limit 1000`), "\n")
        end
    end
end

"""
    gh_can_deploy_to(owner::AbstractString)

Returns whether the current token can create and push to repositories owned by
`owner`.  This is true if `owner` is our user, or an organization we are an active
member of.  Membership is checked through `/user/memberships/orgs/{org}`, which
(unlike `gh_orgs()`) also sees private memberships, such as `jlbuild`'s membership
in `JuliaBinaryWrappers`.  If the token lacks the `read:org` scope needed for that,
we fall back to checking for push access to a repository within the organization.
"""
function gh_can_deploy_to(owner::AbstractString)
    with_gh_token(owner) do
        gh_cache_get!("can_deploy_to_$(owner)") do
            if owner == gh_user()
                return true
            end

            state = gh_api_jq("/user/memberships/orgs/$(owner)", ".state")
            if state !== nothing
                return state == "active"
            end

            push = gh_api_jq("/orgs/$(owner)/repos?per_page=1", "[.[].permissions.push] | any")
            return push == "true"
        end
    end
end

# Query `endpoint`, returning `jq` applied to the result, or `nothing` if the request fails.
function gh_api_jq(endpoint::AbstractString, jq::AbstractString)
    out = IOBuffer()
    ok = with_gh() do gh
        success(pipeline(`$(gh) api $(endpoint) --jq $(jq)`; stdout=out, stderr=devnull))
    end
    if !ok
        return nothing
    end
    return chomp(String(take!(out)))
end

# Only a repository's existence is cached: one that doesn't exist yet may be created
# (e.g. by `gh_create()` or `gh_fork()`) later in the same session.
function gh_repo_exists(repo::AbstractString)
    with_gh_token(repo) do
        gh_cache_get!("repo_exists_$(repo)"; cache_if=identity) do
            return with_gh() do gh
                success(pipeline(`$(gh) api /repos/$(repo)`; stdout=devnull, stderr=devnull))
            end
        end
    end
end

function gh_push_access(repo::AbstractString)
    with_gh_token(repo) do
        gh_cache_get!("push_access_$(repo)") do
            return gh_api_jq("/repos/$(repo)", ".permissions.push") == "true"
        end
    end
end

# Turns `https://github.com/Foo/Bar.git` (or just `Foo/Bar`) into `Foo/Bar`
function gh_repo_name(url::AbstractString)
    m = match(r"^(?:https://github\.com/|git@github\.com:)?([A-Za-z0-9-]+/[A-Za-z0-9._-]+?)(?:\.git)?/?$", url)
    if m === nothing
        throw(ArgumentError("Not a GitHub repository URL: '$(url)'"))
    end
    return String(m.captures[1])
end

function gh_fork(source::String, target_org::String)
    # Fork `source` to the target organization (or our user), using the token for the fork
    fork_name = BinaryBuilderGitUtils.strip_dotgit(basename(rstrip(source, '/')))
    with_gh_token(target_org, fork_name) do
        org_args = target_org != gh_user() ? ["--org", target_org] : []
        with_gh() do gh
            run(`$(gh) repo fork $(source) $(org_args) --clone=false --remote=false`)
        end
    end
end

function gh_create(target::String)
    with_gh_token(target) do
        with_gh() do gh
            run(`$(gh) repo create --public --disable-issues --disable-wiki --license MIT $(target)`)
        end
    end
end

"""
    gh_open_pr(repo, head, title, body; base = nothing)

Open a pull request against the `base` branch (by default, the default branch) of `repo`
from `head` (of the form `owner:branch`) and return its URL.  If a pull request from `head`
is already open, it is reused (pushing to `head` already updated it) and its URL is
returned instead.
"""
function gh_open_pr(repo::AbstractString, head::AbstractString, title::AbstractString, body::AbstractString;
                    base::Union{Nothing,AbstractString} = nothing)
    with_gh_token(repo) do
        pr_url = gh_api_jq("/repos/$(repo)/pulls?state=open&head=$(head)", ".[0].html_url")
        # `--jq` prints `null` as an empty string
        if pr_url !== nothing && !isempty(pr_url)
            return pr_url
        end
        # We use the REST API rather than `gh pr create`, as the latter also queries the
        # parent of a forked `repo`, which may not be accessible with the current token.
        if base === nothing
            base = gh_api_jq("/repos/$(repo)", ".default_branch")
            if base === nothing
                error("Unable to look up default branch of '$(repo)'")
            end
        end
        return with_gh() do gh
            String(readchomp(`$(gh) api -X POST /repos/$(repo)/pulls -f head=$(head) -f base=$(base) -f title=$(title) -f body=$(body) --jq .html_url`))
        end
    end
end

# Run `gh api` with `args`, returning `jq` applied to the result, or `nothing` (with a
# warning holding `gh`'s error output) if the request fails.
function gh_api_jq_or_warn(args::Vector{String}, jq::AbstractString)
    out, err = IOBuffer(), IOBuffer()
    ok = with_gh() do gh
        success(pipeline(`$(gh) api $(args) --jq $(jq)`; stdout=out, stderr=err))
    end
    if !ok
        @warn("GitHub API request failed", args, error=strip(String(take!(err))))
        return nothing
    end
    return chomp(String(take!(out)))
end

"""
    gh_stack_prs(repo, below::Integer, above::Integer)

Link pull request `above` (whose base is the head branch of pull request `below`) into
a GitHub stack (https://gh.io/stacks) on top of `below`, through the Stacks REST API:
`above` is appended to the stack that `below` tops, or, if `below` is in no stack yet,
a new stack of the two is created.  GitHub then shows the stack, offers a "Rebase stack"
button, and, when pull requests are merged through the stack, retargets and rebases the
ones above them.

Returns the stack's number, or `nothing` if the pull requests could not be stacked
(e.g. `below` is in a stack with other pull requests above it, or stacks are not
available for `repo`).  A failure only warns, as the pull requests work without a stack.
"""
function gh_stack_prs(repo::AbstractString, below::Integer, above::Integer)
    with_gh_token(repo) do
        # Each line is `<stack number> <top pull request number>`, or empty if not stacked.
        stack_of(pr) = gh_api_jq_or_warn(
            ["/repos/$(repo)/stacks?pull_request=$(pr)"],
            ".[] | \"\\(.number) \\(.pull_requests[-1].number)\"",
        )

        existing = stack_of(above)
        existing === nothing && return nothing
        if !isempty(existing)
            return parse(Int, first(split(existing)))
        end

        below_stack = stack_of(below)
        below_stack === nothing && return nothing
        if isempty(below_stack)
            args = ["-X", "POST", "/repos/$(repo)/stacks",
                    "-F", "pull_requests[]=$(below)", "-F", "pull_requests[]=$(above)"]
        else
            stack_number, top = parse.(Int, split(below_stack))
            if top != below
                @warn("Not stacking pull request: the pull request below it already has another one stacked above it",
                      repo, below, above, stack_number, top)
                return nothing
            end
            args = ["-X", "POST", "/repos/$(repo)/stacks/$(stack_number)/add",
                    "-F", "pull_requests[]=$(above)"]
        end
        number = gh_api_jq_or_warn(args, ".number")
        return number === nothing ? nothing : parse(Int, number)
    end
end
