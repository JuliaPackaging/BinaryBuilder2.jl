using gh_cli_jll, BinaryBuilderGitUtils
using BinaryBuilderGitUtils: env_gh_token, scrub_token_env, with_token_dir
using Base.ScopedValues

# The token selected by `with_gh_token()`; this is scoped to the task (and the tasks
# it spawns) rather than set in the global `ENV`, where every other `Cmd` would get it.
const gh_token_override = ScopedValue{Union{Nothing,String}}(nothing)

# Where `gh_token_override` came from, for error messages
const gh_token_override_source = ScopedValue{String}("")

# The command that runs `gh`; tests replace it.
const gh_command = ScopedValue{Function}(gh)

# The token `gh` gets run with; `nothing` means it uses its stored login.
current_gh_token() = something(gh_token_override[], env_gh_token(), Some(nothing))

# Describes where `current_gh_token()` comes from, without revealing it.
function current_gh_token_source()
    if gh_token_override[] !== nothing
        return gh_token_override_source[]
    end
    for name in ("GH_TOKEN", "GITHUB_TOKEN")
        if haskey(ENV, name)
            return "the token in `\$$(name)`"
        end
    end
    return "`gh`'s stored login"
end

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
    path = repo === nothing ? owner : "$(owner)/$(repo)"
    return with(f, gh_token_override => token,
                gh_token_override_source => "the `access_tokens` token for '$(path)'")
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
    cmd = scrub_token_env(gh_command[]())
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

"""
    GitHubError

A failed invocation of `gh`: the command (without the values of any fields it sends), a
description of the token it ran with, how it exited, and what it printed to `stderr`.
"""
struct GitHubError <: Exception
    command::String
    token_source::String
    exit_status::String
    message::String
end

function Base.showerror(io::IO, e::GitHubError)
    print(io, "`", e.command, "` failed (", e.exit_status, ", using ", e.token_source, "): ",
          isempty(e.message) ? "no error output" : e.message)
end

# The HTTP status that `gh api` reported, e.g. `gh: Not Found (HTTP 404)`, or `nothing`.
function http_status(e::GitHubError)
    m = match(r"\(HTTP (\d{3})\)", e.message)
    return m === nothing ? nothing : parse(Int, m.captures[1])
end

# Remove the current token, and anything else that looks like a GitHub token, from `str`.
function redact_tokens(str::AbstractString)
    token = current_gh_token()
    if token !== nothing && !isempty(token)
        str = replace(str, token => "<redacted>")
    end
    return replace(str, r"\b(?:gh[a-z]_|github_pat_)[A-Za-z0-9_]{16,}" => "<redacted>")
end

# How `gh args...` is shown in errors: the values of fields (e.g. a pull request's body)
# are left out.
function describe_gh_command(args::Vector{String})
    shown = String[]
    for (idx, arg) in enumerate(args)
        is_field = idx > 1 && args[idx-1] in ("-f", "-F")
        push!(shown, is_field ? string(first(split(arg, "="; limit=2)), "=...") : arg)
    end
    return redact_tokens(string("gh ", join(shown, " ")))
end

"""
    try_gh(args::Vector{String})

Run `gh args...` with the current token (see `with_gh_token()`), returning what it printed
to `stdout`, or a `GitHubError` if it failed.
"""
function try_gh(args::Vector{String})
    out, err = IOBuffer(), IOBuffer()
    proc = with_gh() do gh
        run(pipeline(ignorestatus(`$(gh) $(args)`); stdin=devnull, stdout=out, stderr=err))
    end
    if success(proc)
        return String(chomp(String(take!(out))))
    end
    exit_status = proc.termsignal > 0 ? "signal $(proc.termsignal)" : "exit $(proc.exitcode)"
    message = redact_tokens(strip(String(take!(err))))
    return GitHubError(describe_gh_command(args), current_gh_token_source(), exit_status, message)
end

# `try_gh()`, but throws the `GitHubError`.
function checked_gh(args::Vector{String})
    result = try_gh(args)
    if result isa GitHubError
        throw(result)
    end
    return result
end

function ensure_gh_authenticated()
    result = try_gh(["auth", "token"])
    if !(result isa GitHubError)
        BinaryBuilderGitUtils.use_gh_auth[] = true
        return
    end

    # A token given through the environment or `access_tokens` can't be fixed by
    # logging in interactively.
    if current_gh_token() !== nothing
        error("GitHub token provided through the environment or `access_tokens` is not valid: $(sprint(showerror, result))")
    end

    # If we fall through here, we must authenticate
    @info("Must authenticate to github, please complete authentication flow", reason=result.message)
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
        return checked_gh(["api", "/user", "--jq", ".login"])
    end
end

function gh_orgs()
    gh_cache_get!("orgs") do
        return split(checked_gh(["org", "list", "--limit", "1000"]), "\n")
    end
end

"""
    gh_deploy_obstacle(owner::AbstractString)

Returns `nothing` if the current token can create and push to repositories owned by
`owner`, otherwise a description of why not, including the errors of the requests that
failed.  A token can do so if `owner` is our user, or an organization we are an active
member of.  Membership is checked through `/user/memberships/orgs/{org}`, which
(unlike `gh_orgs()`) also sees private memberships, such as `jlbuild`'s membership
in `JuliaBinaryWrappers`.  If that request fails, e.g. because the token lacks the
`read:org` scope, we fall back to checking for push access to a repository within the
organization.
"""
function gh_deploy_obstacle(owner::AbstractString)
    with_gh_token(owner) do
        gh_cache_get!("deploy_obstacle_$(owner)"; cache_if=isnothing) do
            reasons = String[]
            user = try
                gh_user()
            catch e
                e isa GitHubError || rethrow()
                push!(reasons, sprint(showerror, e))
                nothing
            end
            if owner == user
                return nothing
            end

            state = gh_api_jq("/user/memberships/orgs/$(owner)", ".state")
            if state == "active"
                return nothing
            elseif !(state isa GitHubError)
                return "the membership of '$(something(user, "our user"))' in '$(owner)' is '$(state)', not 'active'"
            end
            push!(reasons, sprint(showerror, state))

            can_push = gh_api_jq("/orgs/$(owner)/repos?per_page=1", "[.[].permissions.push] | any")
            if can_push == "true"
                return nothing
            end
            push!(reasons, can_push isa GitHubError ? sprint(showerror, can_push) :
                "$(current_gh_token_source()) has no push access to the repository listed by `/orgs/$(owner)/repos`")
            return join(reasons, "\n")
        end
    end
end

# Query `endpoint`, returning `jq` applied to the result, or a `GitHubError` if the request fails.
gh_api_jq(endpoint::AbstractString, jq::AbstractString) = try_gh(["api", String(endpoint), "--jq", String(jq)])

# Only a repository's existence is cached: one that doesn't exist yet may be created
# (e.g. by `gh_create()` or `gh_fork()`) later in the same session.  Any failure other than
# GitHub saying that there is no such repository is thrown.
function gh_repo_exists(repo::AbstractString)
    with_gh_token(repo) do
        gh_cache_get!("repo_exists_$(repo)"; cache_if=identity) do
            result = gh_api_jq("/repos/$(repo)", ".full_name")
            if result isa GitHubError
                http_status(result) == 404 || throw(result)
                return false
            end
            return true
        end
    end
end

"""
    gh_push_obstacle(repo::AbstractString)

Returns `nothing` if the current token can push to `repo`, otherwise a description of why
not, including the error if the request failed.
"""
function gh_push_obstacle(repo::AbstractString)
    with_gh_token(repo) do
        gh_cache_get!("push_obstacle_$(repo)"; cache_if=isnothing) do
            result = gh_api_jq("/repos/$(repo)", ".permissions.push")
            if result isa GitHubError
                return sprint(showerror, result)
            end
            return result == "true" ? nothing : "$(current_gh_token_source()) has no push access to it"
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
        pr_url = checked_gh(["api", "/repos/$(repo)/pulls?state=open&head=$(head)", "--jq", ".[0].html_url"])
        # `--jq` prints `null` as an empty string
        if !isempty(pr_url)
            return pr_url
        end
        # We use the REST API rather than `gh pr create`, as the latter also queries the
        # parent of a forked `repo`, which may not be accessible with the current token.
        if base === nothing
            base = checked_gh(["api", "/repos/$(repo)", "--jq", ".default_branch"])
        end
        return checked_gh(["api", "-X", "POST", "/repos/$(repo)/pulls", "-f", "head=$(head)", "-f", "base=$(base)",
                           "-f", "title=$(title)", "-f", "body=$(body)", "--jq", ".html_url"])
    end
end

# Run `gh api` with `args`, returning `jq` applied to the result, or `nothing` (with a
# warning holding the error) if the request fails.
function gh_api_jq_or_warn(args::Vector{String}, jq::AbstractString)
    result = try_gh(["api", args..., "--jq", String(jq)])
    if result isa GitHubError
        @warn("GitHub API request failed", exception=result)
        return nothing
    end
    return result
end

"""
    gh_create_release(repo, tag, files)

Create the release `tag` of `repo` from its existing tag, holding `files`.  If that fails,
an existing release (e.g. of an earlier deployment) is deleted and the creation tried
again.  If there is nothing to delete either, the error of the creation is thrown.
"""
function gh_create_release(repo::AbstractString, tag::AbstractString, files::Vector{String})
    create_args = ["release", "create", "--repo", String(repo), String(tag), "--title", String(tag),
                   "--notes", "", "--verify-tag", files...]
    with_gh_token(repo) do
        result = try_gh(create_args)
        if !(result isa GitHubError)
            return
        end
        @warn("Unable to create GitHub release, deleting any existing one to try again", repo, tag, exception=result)
        deleted = try_gh(["release", "delete", "--yes", "--repo", String(repo), String(tag)])
        if deleted isa GitHubError
            @warn("Unable to delete GitHub release", repo, tag, exception=deleted)
            throw(result)
        end
        checked_gh(create_args)
        return
    end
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
