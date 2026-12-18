# github

The GitHub catalog plugin: a worktree effect and a resource observation
contract, plus watcher subscription wiring, reconciled from the production
GitHub configuration this repository was originally bootstrapped with.

Plecture core knows nothing about GitHub. Everything GitHub-shaped lives here:
URL parsing, branch resolution, worktree acquisition, check-run/status
rollup, and linked-PR discovery.

## Watcher and observation

The supervised GitHub watcher receives core subscription membership through a
stdio snapshot at startup and subsequent deltas. It keeps per-resource watch
state in its service-only `PLECT_DATA_DIR`. Core owns the subscription ledger.

For a v0.4.0 upgrade, the old baseline is inside the watcher's
`subscriptions.json`, not a separate watch-state file. Follow the
[watcher state migration](../../docs/migrations/github-watcher-state.md) before
starting the new service to retain that baseline; the core subscription
importer moves membership separately.

Standalone issue and pull-request `observe` actions run without the watcher
service. The watcher and observation helpers share App token and rate budget
caches through `PLECT_CACHE_DIR`. Pull-request query populations use their
declared poll and subscribe means.

An issue observation links a pull request in the same repository that GitHub
lists as closing the issue, whose description closes it with a closing keyword
(`Closes #N`, `Fixes owner/repo#N`, ...) whatever branch it targets, or whose
head is the default `issue/<number>` branch. `resources/issue.toml` states how
one is chosen among several. The observation sees only the issue, not a
session, so a pull request on a custom `issue_branch_template` branch or a
tagged session's branch (`issue/<number>+<tag>`) is linked only when its
description closes the issue; without one it stays unlinked.

## Contents

- `plugin.toml` — declares the executables this plugin builds or ships:
  `github-worktree` (setup/cleanup), `github-issue-pr` (observe,
  query-pulls), `github-watcher` (serve/gh-api),
  `github-webhook-receiver` (subscribe-pulls), and `gh-app-token`
  (mint/cache a GitHub App installation token), all built from `src/`, this
  plugin's own Go module (`src/cmd/github-worktree`,
  `src/cmd/github-issue-pr`, `src/cmd/github-watcher`,
  `src/cmd/github-webhook-receiver`, `src/cmd/gh-app-token`); plus
  `gh-guard` (`scripts/gh-guard`) and `gh-app-guard`
  (`scripts/gh-app-guard`), shipped shell shims, not build targets.
- `tasks/worktree.toml` — declares the session-scoped `worktree` effect: acquires/releases the git worktree
  a GitHub issue/PR resource maps to, on a branch it chooses itself, and
  outputs `workspace_dir` and `branch`. A workflow names that output as its
  `workdir` (see "Workflow example" below). The session id a GitHub URL
  resolves to comes from `resources/issue.toml` and
  `resources/pull_request.toml`.
- `resources/issue.toml`, `resources/pull_request.toml` — the standalone observation contracts, one per resource kind
  (`plect resource status`): resource kind, CI check rollup, issue
  completion, revision, linked PR, mergeability, and GitHub's own aggregate
  review decision. `pull_request.toml`'s observer also declares
  `[pull_request.query]`: a workflow population source with both `poll`
  and `subscribe` means (see "Query (population source)" below).
- `tasks/gh_guard.toml` — produces a directory an agent-runtime plugin's
  task composes as a generic PATH-prepend input (see
  `docs/design/plugin-boundary-contracts.md`'s GitHub CLI Guard section),
  so every `gh` a session's shell resolves is `scripts/gh-guard` instead of
  the real binary — mechanically denying `pr merge`/`issue close`/`pr
  close` (and their `gh api` equivalents) so a session can't act on a
  forgotten or de-prioritized "don't merge" instruction. It authenticates
  as nothing itself, so the wrapped `gh` falls back to whatever `gh auth`
  is already ambient on the host — **operator-auth only**. An App-only
  deployment must not wire this task; it composes `gh_app_guard` instead.
  Opt-in: wire it only into workflows that want it. See
  `scripts/gh-guard_selftest.sh` at the repository root for its behavior
  tests.
- `tasks/gh_app_guard.toml` — the same PATH-prepend composition as
  `gh_guard`, except the generated `gh` wrapper (`scripts/gh-app-guard`)
  also authenticates: it mints and caches a GitHub App installation access
  token (via `gh-app-token`) and sets `GH_TOKEN` for the delegated `gh`
  child process only, before applying the same merge/close denial. A
  session composes one guard or the other, never both. See "App auth"
  below and `scripts/gh-app-guard_selftest.sh` at the repository root.
- `tasks/work.toml`, `tasks/review.toml` (+ `review.md`), `tasks/investigate.toml`,
  `tasks/respond.toml` — generic task documents: the mechanism-level
  instruction, `done_when`, and completion contract for working an issue,
  reviewing a pull request, investigating an issue, and addressing review
  comments. They ship no `[[chains]]` and no team-specific process (a
  project-board integration, a PR-description convention, a code-review
  house style, which reviewer workflow gates a work session) — a host
  composes those by declaring its own document that sets
  `extends = "official.github.work"` (etc.) and adds chains/instructions
  there. See `docs/language/tasks.md`'s Extension section.

Out of scope for this plugin: which agent CLI runs the session (a Claude or
Codex task/workflow pack is a separate plugin), and the workflow that wires
the `worktree` effect plus an agent pack together.

**Removed:** a GitHub Projects v2 item id (`PVTI_...`) is no longer an
accepted resource identifier. It was never reachable through shipped
dispatch — the `issue`/`pull_request` resources' `match` regexes above only match an
issue or pull request URL — so the `gh api graphql` resolution path that
used to back it (ambient-`gh`-authenticated, never App-aware) was dead
code, removed rather than kept behind a deprecation shim. See
`docs/migrations/github-worktree-pvti-removal-migration.md` for the rare
case (a custom `match` pattern, or a direct `github-worktree` invocation)
where this is a live change.

## Cleanup

`plect destroy` always releases the worktree it acquired. Whether it also
deletes the session's local branch is decided when the session is created, like
GitHub's "automatically delete head branches" repository setting: the
`worktree` node's `delete_branch` input (default `false`, keep the branch).
Setup records it as the node's `delete_branch` output, and cleanup reads that
output.

Deletion is local only, and it uses a safe `git branch -d`: a branch carrying
commits that are not merged survives regardless of `delete_branch`, so
unmerged work is never deleted. The remote branch is never touched.

`plect destroy --force` removes the worktree even when it has uncommitted
changes, and those changes are lost. It does not turn branch deletion on or
make it unsafe.

A worktree with initialized submodules is released without `--force` when it
is clean by `git status --ignore-submodules=none`: no modified or untracked
file in the worktree or in any submodule, and every submodule checked out at
the commit the worktree records. A locked worktree is never released without
`--force`. The submodules' repositories go with the worktree, so a submodule
commit that is neither checked out nor pushed is lost.

### A kept branch in the next session

A pull request session started again on a branch an earlier session kept
starts from the pull request head, unless that would drop a commit. Setup
compares the kept branch with the head commit GitHub reports for the pull
request:

| Kept branch | Setup |
|---|---|
| Behind the head | Fast-forwards it to the head. |
| At or ahead of the head | Uses it as is, unpushed commits included. |
| Diverged from the head | Uses it as is and prints a warning naming both commits. With `reset_diverged_branch = true`, moves it to the head instead, and its own commits are no longer on the branch. |

A branch diverges when the pull request is rewritten after the earlier session
fetched it: a force-push, or a rebase onto the base branch after a parent pull
request in a stack is squash-merged. A workflow that never commits to the pull
request's branch, such as a review, can set `reset_diverged_branch = true` so it
always starts from the head. The head is followed after the head branch is
deleted too, through the pull request's `pull/<number>/head` ref. An issue
session's branch has no pull request head, so it is used as is.

### Change the policy for one session

The `delete_branch` output is mutable. To change one session's policy without
changing its workflow, rewrite the output before destroying it:

```bash
plect state set-output <session> --node <id> '{"delete_branch":false}'
plect destroy <session>
```

`<id>` is the `worktree` node's id in the session's workflow (`worktree` in the
example below).

The rewrite holds only until the worktree node is set up again. A rebuilt node
records the creation-time `delete_branch` again. A rebuild can come from a
command (`plect up --force-recreate`, or a rebase that rebuilds the node) or
happen on its own (an invalidated prerequisite, or a rebuild after the
worktree's liveness check fails). Check the output with `plect status <session>` before destroying,
and re-apply the rewrite after a rebuild.

### Restore a deleted branch

Only the local branch is deleted, and only once it is merged, so its commits
are still reachable. Run these in the repository's primary checkout. While the
remote branch still exists, recreate the local one from it:

```bash
git fetch origin <branch>
git branch <branch> FETCH_HEAD
```

Otherwise recreate it at the commit it pointed at. `plect destroy` prints git's
`Deleted branch <branch> (was <commit>)` under the worktree node's line; when
the branch was merged in the primary checkout, `git reflog` lists that merge
with the same commit:

```bash
git branch <branch> <commit>
```

## Query (population source)

`resources/pull_request.toml`'s pull request observer declares
`[pull_request.query]`
(`docs/adr/2026-09-05-standing-session-dispatch.md`, "Query contract: one
purpose with poll and subscribe means"): the item source a workflow's
`[[workflow.populations]]` entry binds to keep one session present per
matching pull request. `query.poll` is the sole authority for presence and
absence; `query.subscribe` only accelerates admission of a pull request
poll would confirm anyway, so a population entry always sets `poll_every`
for this observer and never `expire_after`.

- **`github-issue-pr query-pulls`** — the poll means: one complete REST
  list-pull-requests scan per requested repository, paginated to
  exhaustion, filtered by `--labels` (every one must be present),
  `--state` (`open`/`closed`/`all`), and `--draft`. Prints one JSON array on
  stdout; any fetch or parse failure fails the whole snapshot rather than
  printing a partial one. It favors the same deployment-level GitHub App
  auth `github-watcher serve` reads (`GITHUB_WATCHER_APP_*`, see "App auth"
  below) over `--watcher-bin`'s shared rate budget, since a query means
  invoked by a resident evaluator has no per-call `app_id`/`private_key_path`
  input to select a token by.
- **`github-webhook-receiver subscribe-pulls`** — the subscribe means: an
  HTTP service that verifies each delivery's `X-Hub-Signature-256` against
  `GITHUB_WEBHOOK_RECEIVER_SECRET` (required; the process refuses to start
  without it) and, for each verified `pull_request` delivery whose current
  state matches the same `--repositories`/`--labels`/`--state`/`--draft`
  filter, writes one JSON item to stdout. An unverified delivery, a
  non-matching verified delivery, or a non-`pull_request` event yields
  nothing — subscribe only ever reports a match, never an absence; poll
  above stays the sole authority for that. Exposing this service's endpoint
  publicly and provisioning its secret are deployment infrastructure, not
  something this binary or `plugin.toml` does.

Both share the query's item shape: `resource` (the pull request URL,
required) plus optional `owner`/`repository` identity decomposition —
never a `state_schema` fact (`plugins/github/src/internal/pullquery`'s
self-test asserts the two never overlap).

## Parameters

Author-declared values a workflow sets to steer this plugin's configs
without replacing them (the parameterization rung of
`docs/design/task-nesting.md`'s customization ladder). The `worktree`
effect's parameters go in its workflow node's `inputs`:

| Parameter | Meaning |
|---|---|
| `dirs_root` | Root worktree containers are laid out under when `workspace_layout_root` is unset. Empty = `$HOME/workspace_dirs`. |
| `workspace_layout_root` | Root the `github.com/<owner>/<repo>/<branch>` worktree containers are laid out under. Empty = `dirs_root`. |
| `issue_branch_template` | Branch name an issue resource maps to. Placeholders: `{owner}`, `{repo}`, `{number}`. Default `issue/{number}`. A pull request's branch always comes from its head ref. |
| `tagged_branch_suffix` | Suffix appended for a tagged session, separator included. Placeholder: `{tag}`. Default `+{tag}`. |
| `delete_branch` | `true` to delete the session's local branch (safely, `git branch -d`) when the session is destroyed. Default `false`. Recorded as the mutable `delete_branch` output; see Cleanup. |
| `reset_diverged_branch` | `true` to move a kept pull request branch that has diverged from the pull request head to the head when a session starts, instead of keeping it and warning. Default `false`. See "A kept branch in the next session". |

## Workflow example

A workflow declares its entry resource and, optionally, the directory its
non-preparation nodes run in. The `worktree` node is the `workdir` producer,
so it runs in the user's home directory and every other node runs in the
checkout it creates:

```toml
[pull_review]
kind     = "workflow"
resource = "official.github.pull_request"
workdir  = { from = "nodes.worktree.outputs.workspace_dir" }

[[pull_review.nodes]]
id   = "worktree"
uses = "official.github.worktree"

[pull_review.nodes.inputs]
workspace_layout_root = "~/worktrees"
issue_branch_template = "work/{number}"
delete_branch         = true
```

## App auth

`gh_app_guard` is an alternative to `gh_guard` for a session that must
authenticate as a shared GitHub App installation instead of the operator's
own `gh auth login`. With `private_key_path`, the wrapper mints an installation access
token (App JWT → `POST /app/installations/{id}/access_tokens`), caches it
with an expiry skew so a long-running session doesn't have to re-mint on
every call, and refreshes it once that skew window is entered — with file
locking around the cache so two `gh` invocations racing an expired cache
mint exactly once. Merge/close stays denied under the App identity too,
checked before the credential source runs.

Inputs, operator-provisioned — none of these belong in committed config:

| Input | Meaning |
|---|---|
| `app_id` | The GitHub App's id, required with `private_key_path`. |
| `installation_id` | The installation id, if known; used with `private_key_path`. |
| `owner`, `repo` | Alternative to `installation_id` in key-path mode: the wrapper resolves the installation id for this repository on first mint. |
| `private_key_path` | Path to the App's PEM private key. Operator-provisioned, outside any repo, mode 0600 — this plugin never writes the key itself, only reads the path it's given. |
| `token_command` | Host command and arguments as an array; an alternative to `private_key_path`. |

```toml
[[nodes]]
id   = "gh_app_guard"
uses = "official.github.gh_app_guard"

[nodes.gh_app_guard.inputs]
app_id            = "123456"
installation_id   = "789012"
private_key_path  = "/etc/plect/gh-app.pem"
```

To keep the App private key outside the session user, give `gh_app_guard` a
host command as an argument array in `token_command` and omit
`private_key_path`:

```toml
[nodes.gh_app_guard.inputs]
token_command = ["/usr/local/bin/installation-token", "get", "--installation", "789012"]
```

The command runs without a shell once for each allowed `gh` call. It must
print exactly one nonempty token line. Failure, empty output, or multiple
lines fail the call; diagnostics name the command and exit status but omit its
output. Merge and close are denied before the command runs. The plugin does
not cache or write command-provided tokens to disk; reuse belongs to the
command. `private_key_path` and `token_command` are mutually exclusive.

The only on-disk copy of the minted token's plaintext is the cache file
inside the wrapper's own reported directory (`.token-cache.json`, mode
0600), removed on session cleanup along with the rest of that directory.
`gh-app-token`'s own errors — a missing/unreadable private key, a rejected
mint — never fold key or token bytes into their text, so the wrapper's
failure output is safe to surface as-is.

`official.github.worktree` can use the same App identity for raw git network
I/O and for fetching pull request/issue metadata (head branch, title,
state). A session supplies `app_id`, `private_key_path`, and optionally
`installation_id` or `owner`/`repo` as task-level inputs. Unlike
`gh_app_guard`, worktree does not accept `token_command`; its process must be
able to read the private key. Setup reads those values from `session.inputs`
and runs git with process-local config that clears ambient credential helpers, installs
a scoped `https://github.com` helper backed by `gh-app-token credential`, and
rewrites GitHub SSH remote URLs to HTTPS for that git process. The metadata
fetch authenticates the same way, but directly over HTTP rather than through
`gh` — it replaces whichever of `gh api` (direct) or `github-watcher`'s
shared rate budget setup would otherwise use. When `installation_id` is empty
and `owner`/`repo` are not supplied, both the git credential helper and the
metadata fetch resolve the installation from the resource owner/repo. Both
also share the same locked token cache and expiry skew as `gh_app_guard`, so
whichever runs first mints the installation token and the other reuses it,
each minting or reusing independently if the other's call never happens (a
metadata-only run before any git operation, or vice versa). With those inputs
absent, worktree acquisition uses the host's ordinary git credential
configuration and gh-api client unchanged.

If the private key is kept away from the session user, worktree cannot use
its App auth path. Omitting its App inputs makes git use ambient host
credentials and makes metadata use ambient `gh auth`, unless the selected
`github-watcher gh-api` has separate App auth. A command-only App deployment
therefore needs another credential source for worktree until worktree supports
`token_command`.

```bash
plect up https://github.com/acme/widgets/issues/42 --inputs '{
  "app_id": "123456",
  "installation_id": "789012",
  "private_key_path": "/etc/plect/gh-app.pem"
}'
```

**`github-watcher serve` can authenticate as one deployment-level GitHub App
installation instead of the operator's own `gh auth`.** It is a single
resident service shared across sessions (declared in the operator's
`<config-home>/services/*.toml`),
not a per-session task in a plan, so there is no per-call installation
context to select a token by — this is deliberately one App id/installation
per deployment, set via environment rather than `gh_app_guard`'s per-session
task inputs. `github-watcher gh-api`, the cross-process helper the workspace
`worktree` effect and resource observation call into, shares the same auth
environment, so both the poll loop and config-layer `gh api` calls
authenticate as the one installation. Set these on the `github-watcher serve`
process (and anywhere `gh-api` runs standalone):

| Env var | Meaning |
|---|---|
| `GITHUB_WATCHER_APP_ID` | The GitHub App's id, required with `GITHUB_WATCHER_APP_PRIVATE_KEY_PATH`. |
| `GITHUB_WATCHER_APP_INSTALLATION_ID` | The installation id, if known; used with key-path auth. |
| `GITHUB_WATCHER_APP_OWNER`, `GITHUB_WATCHER_APP_REPO` | Alternative to `GITHUB_WATCHER_APP_INSTALLATION_ID` in key-path mode. |
| `GITHUB_WATCHER_APP_PRIVATE_KEY_PATH` | Path to the App's PEM private key. Exactly one of this and `GITHUB_WATCHER_APP_TOKEN_COMMAND` is required when App auth is configured. |
| `GITHUB_WATCHER_APP_TOKEN_COMMAND` | JSON array of the host command and arguments, supplied in the service env file. Alternative to `GITHUB_WATCHER_APP_PRIVATE_KEY_PATH`. |
| `GITHUB_WATCHER_APP_BASE_URL` | GitHub API base URL override (default `api.github.com`). |
| `PLECT_CACHE_DIR` | Plugin cache directory supplied by plect to every executable. The watcher, `gh-api`, and observation helpers share the rate budget there; key-path auth also stores its token cache there. |

With key-path auth, `serve` mints once at startup
and exits non-zero if the private key is unreadable or the mint is rejected,
instead of staying process-healthy while every subsequent fetch dies quietly.
For command-based auth, an env file can contain:

```text
GITHUB_WATCHER_APP_TOKEN_COMMAND=["/usr/local/bin/installation-token","get","--installation","789012"]
```

The watcher validates the command once at startup, calls it for each API request, and retries once with a
fresh command result after HTTP 401. Its `gh-api` helper calls the command
once per `gh` call; `github-issue-pr query-pulls` also calls it once per API
request when it uses the same deployment environment. Command output stays in
process memory; the plugin does
not cache it. A failing or malformed command result fails that request with
a diagnostic that omits the token text.
Multi-installation watcher auth (a per-session or per-repository identity)
stays out of scope until a concrete consumer needs it.

`github-issue-pr observe` accepts a bare-`gh`, no-App-auth mode (omitting
`--watcher-bin`), which the shipped `resources/issue.toml`/`pull_request.toml`
configs never select — they always pass `--watcher-bin` so calls route
through the shared rate budget above. It has no App-auth inputs of its
own, so invoking it directly without that flag is operator-auth only and
out of scope for an App-only deployment. (`github-issue-pr query-pulls`,
covered under "Query" above, is different again: it favors
`GITHUB_WATCHER_APP_*` over `--watcher-bin` outright, with no per-call
App-auth flags of its own — there is no session to carry them.)
`github-worktree` is different:
its `--app-id`/`--private-key-path` App-auth inputs (see above) win
outright over its own `--watcher-bin` selection, so a direct
`github-worktree setup` invocation authenticates as the App whenever
those inputs are set, `--watcher-bin` or not. Without them, the metadata
fetch falls back to whatever `--watcher-bin` selects: ambient `gh auth`
if omitted, or `github-watcher gh-api`'s own credential source if
passed — which is itself ambient `gh auth` unless that deployment's
`GITHUB_WATCHER_APP_*` env (see above) is configured.

### One credential story for an App-only deployment

An App-only deployment (a GitHub App installation only — no operator
personal or shared `gh auth login` anywhere) wires all three call sites
below to that same App identity, and never wires `gh_guard`:

| Call site | Wire this | Not this |
|---|---|---|
| Session `gh` calls (agent runtime) | `gh_app_guard`, composed as the runtime's `path_prepend` input | `gh_guard` — operator-auth only, see above |
| `official.github.worktree` git operations and metadata fetch | `app_id` and `private_key_path` (plus optional installation or repository inputs), passed at `plect up` time; the worktree process must be able to read the key | `token_command` is unsupported. Without worktree App inputs, git falls back to ambient host credentials and metadata to ambient `gh auth` (or the watcher's App auth, if configured) |
| `github-watcher serve` and its `gh-api` helper (resident, cross-session) | The `GITHUB_WATCHER_APP_*` deployment env vars | Ambient `gh auth login` on the host running `plect serve` |

With all three wired, no `gh auth login` needs to run anywhere in the
deployment — each call site independently mints or reuses its own GitHub
App installation token, on its own schedule, with no shared process state
between them beyond the on-disk token cache each was given.

## Install

Register this repository as a catalog and enable the plugin:

```bash
plect catalog add official git+https://github.com/kecbigmt/plecture --subdir plugins --revision main
plect plugin add official/github
```

`--subdir plugins` scopes the catalog root (and the fetch/verify/mount trust
space) to this repository's `plugins/` subtree, where `plugins/catalog.toml`
lives — not the whole repository. This plugin's own config
(tasks/resources) never encodes the alias you register under: it
resolves its executables through `{ bin = "github-worktree" }`'s plugin-local
bare-name reading, which resolves against the containing plugin regardless of
which alias you chose.

To run the watcher, declare it in `<config-home>/services/github-watcher.toml`
and start `plect serve`:

```toml
[[services]]
name = "github-watcher"
executable = "official/github/github-watcher"
env_file = "/path/to/private/github-watcher.env"
args = ["serve"]
restart = "on-failure"
health = { type = "process" }
```

The executable reference uses the catalog alias selected at install time.
The env file holds deployment credentials and must be owner-readable only.

## Requirements

- `git`
- the `gh` CLI on PATH — authenticated via the operator's own `gh auth
  login` by default. An App-only deployment replaces every use of that
  ambient auth instead of running `gh auth login` at all — see "One
  credential story for an App-only deployment" above.
- a Go toolchain, to build this plugin's Go executables at `plect plugin
  add`/`update` time (see `docs/design/plugin-packaging.md`'s Executable
  Build Model)

## Residual config

What stays in your own config after enabling this plugin:

- Resource allowlist entries (`resource_allowlist` in `config.toml`) for the
  owners/repositories you allow `plect create` to dispatch against.
- Dirs root choice (the `worktree` node's `dirs_root` input; default
  `$HOME/workspace_dirs`), and a
  per-repository `<repoDir>/.plect/base-branch` file for a repository that
  branches from something other than its actual default (a git-flow repo
  branching from `develop`, say).
- Whether you compose the GitHub worktree effect/tasks with a Claude,
  Codex, or other agent workflow pack.
- Team-specific process on top of `work` / `review` / `respond` /
  `investigate` — project-board integration, PR-description conventions,
  house review style, and which reviewer workflow (if any) gates a work
  session — these are yours: declare your own document extending the
  plugin's (`extends = "official.github.work"`, and so on) in a trusted
  config layer. See `docs/language/tasks.md`'s Extension section for what
  an extension may add (`[[instructions]]`, `[[chains]]`, `done_when`
  leaves).
- The operator service declaration and private environment file for
  `github-watcher serve`, if resource change notifications are needed.

## Compatibility fixtures

`testdata/compat/<tag>/` holds this plugin's task declarations as of the
latest tagged release (`config/tasks/`) and a `scenarios.toml` in the
effect-scenario format. `TestShippedEffects_ReleasedDeclarationsAndRecordsStillRun`
(`go test -tags integration ./app/internal/task`) runs it under both the
released and the current declarations against the plugin's current
executables, so updating the plugin cannot break a session created under that
release. Scripts run as checked in and the other executables are built with their
manifest `build` command; the programs a declaration launches in a terminal
(the `claude`/`codex` CLI itself) and the system tools stay stand-ins under
`testdata/effects/`.
The scenarios cover the two CLI guard effects.

Refresh the fixtures when a release is tagged:

```bash
tag=$(git describe --tags --abbrev=0)
dir=plugins/github/testdata/compat
old=$(ls "$dir")
[ "$old" = "$tag" ] || git mv "$dir/$old" "$dir/$tag"
git rm -rqf "$dir/$tag/config"
mkdir -p "$dir/$tag/config"
git archive "$tag" plugins/github/config/tasks | tar -x -C "$dir/$tag/config" --strip-components=3
git show "$tag:plugins/github/testdata/effect-invocations.txt" | grep -E '^(==|outputs)'
```

The rest of the directory carries over to the new tag. Set each `self` in its `scenarios.toml` to the `outputs:` line the
last command prints for that effect, so the scenarios carry the shape that
release recorded. When a stand-in under `testdata/effects/`
changes how an executable answers, the released declarations run against the
new answer too; keep them passing rather than editing the fixture.
