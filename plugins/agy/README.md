# agy

A headless agent runtime for Google's Antigravity CLI (`agy`). Each batch of
events taken from the session inbox becomes one `agy -p` turn, and every turn
of a session continues one `agy` conversation.

`agy` serves models from more than one vendor (`agy models` lists Gemini and
Claude ids). This runtime does not make a session "Gemini" by itself: the
`model` input does. A workflow that depends on the vendor sets `model`
literally, and can read it back as `nodes.<id>.outputs.model`.

## Contents

- `config/tasks/headless_runtime.toml`: the runtime effect. Setup starts
  `agy-headless-worker` in the workflow's terminal through
  `{ terminal = "..." }` and waits until the worker reports ready.
- `config/channels/headless_delivery.toml`: an `inbox` channel. Core holds
  the events its binding selects until the worker acknowledges them.
- `scripts/agy-headless-worker`: the worker loop described under Turn
  sequence.
- `scripts/agy-agent-activity`: records turn boundaries, answers the
  effect's `[health].activity` probe, and publishes a turn's reply as
  `plect.message`.

## Install

```bash
plect catalog add official git+https://github.com/kecbigmt/plecture --subdir plugins --revision <tag-or-commit>
plect plugin add official/agy
```

A session using this plugin also needs a `[terminal]`-declaring effect in the
workflow, such as `official/tmux`'s `pane`.

### Sign in once by hand

`agy` must be on the `PATH` of the terminal the worker runs in, and the user
that runs it must be signed in. The runtime never signs in and never reads
the cached login. Before the first session, run this as that user in an
interactive terminal and complete the Google sign-in it starts:

```bash
agy
```

Then confirm a non-interactive turn works:

```bash
agy --output-format json --model gemini-4-neon-low -p="Reply with exactly: OK"
```

## Parameters

Inputs of `headless_runtime`, set on the node that selects it:

| Input | Meaning |
|---|---|
| `model` | Required. Passed as `--model` on every turn. Any id `agy models` lists, from any vendor; restricted to letters, digits, `_`, `.`, `:` and `-` because it is typed into the terminal. |
| `effort` | `low`, `medium`, `high`, `xhigh` or `max`, passed as `--effort`. Empty passes no flag. Do not combine it with a model id that already ends in a different effort: `agy` rejects the pair. |
| `permission_mode` | `skip-permissions` (default) passes `--dangerously-skip-permissions`. `accept-edits`, `auto` and `plan` pass `--mode <value>`. Empty passes neither. |
| `launch_env` | JSON object of environment variables exported on the launch line. Keys must be valid environment variable names; values are shell-quoted. It cannot override the inputs above. |
| `path_prepend` | Directory prepended to the worker's `PATH`, for example a guard directory another effect produced. |
| `state_root` | Directory the worker's state lives under, in `<state_root>/<session>/<id>`: each new session gets its own `<id>` directory, and a restart reuses it. Empty means a temporary directory, which a reboot may clear; the conversation id is lost with it. |
| `launch_timeout` | How long setup waits for the worker to report ready, as `"<seconds>s"`. Default `120s`. |
| `publish_events` | Core events to publish, without the `plect.` prefix. Only `"message"` exists. Default `["message"]`. |
| `message_envelope` | Format of each event in a turn's prompt. Placeholders: `{type}`, `{body}`, `{summary}`, `{body_or_summary}`, `{url}`, `{url_suffix}`. Default `[{type}] {body_or_summary}{url_suffix}`. |

Outputs: `pid` (the worker), `state_dir`, and `model`.

`headless_delivery` takes no inputs.

```toml
[gemini_reviewer]
kind     = "workflow"
resource = "pull_request"

[[gemini_reviewer.nodes]]
uses = "official.tmux.pane"

[[gemini_reviewer.nodes]]
id   = "guard"
uses = "official.github.gh_guard"

[[gemini_reviewer.nodes]]
id   = "agent"
uses = "official.agy.headless_runtime"

[gemini_reviewer.nodes.inputs]
model            = "gemini-4-neon"
effort           = "high"
path_prepend     = { from = "nodes.guard.outputs.dir" }
message_envelope = "{type}: {body_or_summary}{url_suffix}"

[[gemini_reviewer.event.channel]]
name    = "runtime"
uses    = "official.agy.headless_delivery"
include = ["plect.instruction", "user.emit", "resource.*"]
```

Substitute your own catalog alias for `official`.

## Turn sequence

The worker repeats one pass:

1. `plect inbox take` with a wait. Nothing pending means wait again.
2. A batch delivered before waits two seconds per earlier delivery.
3. Render the batch into one prompt: an instruction to answer every entry
   once, then each event numbered in log order and shaped by
   `message_envelope`.
4. Write the `working` status. A failed write is retried without taking
   again.
5. Run `agy --output-format stream-json --model <model> [--effort <effort>]
   [permission flag] [--conversation <id>] -p=<prompt>`, with stdin closed
   and stdout written to `<state_dir>/log/<time>.jsonl`.
6. Store the conversation id the turn reported in
   `<state_dir>/conversation_id`, whether or not the turn succeeded.
7. The turn succeeded only if `agy` exited 0 and its `result` event reports
   `status: SUCCESS`.
8. Publish `result.response` as `plect.message` with
   `message_id = <session>/<batch id>`, `role = assistant` and
   `source = agy`. An empty response publishes nothing.
9. `plect inbox ack`, then `plect tick`.

A pass that fails at step 3, 5, 7, 8 or 9 ends without an acknowledgement, and
the next take returns the same batch. A turn that already finished for a
batch is not run again, and a reply already published is not published
again.

`plect down` stops the worker, and the worker stops a running turn. `plect
up` starts a new worker on the same state directory, so the next turn
resumes the same conversation; setup drops the previous run's health, so a
restarted session reads healthy until its first turn. A session destroyed
and created again under the same name gets a new state directory and a new
conversation.

A batch whose turn finished on an earlier delivery skips steps 3 to 7. Its
status never shows `working`.

Diagnostics go to `<state_dir>/err/`: each turn's stderr, and the inbox and
reply-publication errors.

## Failures

A failed pass makes the effect's `[health].alive` probe fail until a later
pass succeeds. Core delivers a batch three times, then parks it and records
`plect.channel.error`.

| Failure | What `agy` does | What happens |
|---|---|---|
| The host is not signed in | Waits 60 s for a sign-in, then exits 1 | Three deliveries of about 60 s each, then the batch is parked. Sign in by hand. |
| Unknown `model`, or `model` and `effort` disagree | Exits 1 with `invalid model selection` | Three deliveries, then the batch is parked. Fix the input and restart the session. |
| A turn ends in an error or a timeout after partial output | Exits non-zero | The next delivery resumes the same conversation, which already holds the prompt. |
| The worker or its terminal is stopped mid-turn | The turn is interrupted | The batch stays unacknowledged. After `plect up` it is delivered again into the same conversation. |
| The stored conversation no longer exists, for example after `agy conversations clean` | Exits 1 with `conversation "<id>" not found` | Every delivery fails. Delete `<state_dir>/conversation_id` to start a new conversation. |

## Known limits

- **No MCP servers and no hooks.** `agy` 1.5.22 has no per-invocation way to
  register either: `--settings` rejects `mcpServers` and `hooks`, and `agy
  mcp add` changes the signed-in user's configuration for every `agy`
  session on the host. A session gets whatever MCP servers and hooks that
  user has configured.
- **The model belongs to the invocation, not the conversation.** `agy`
  resumes a conversation on whatever `--model` the invocation names, and on
  the user's saved default when it names none. The worker therefore names
  the model on every turn. Changing `model` on a live session changes the
  model mid-conversation.
- **`agy` does not attest the model.** Its output echoes the `--model` flag
  and nothing more.
- **An unauthenticated host is slow to fail.** Each delivery waits 60 s
  before it fails.
- **The prompt is one command-line argument**, so a batch larger than the
  kernel's single-argument limit (128 KiB on Linux) fails its turn.
- **Conversations are not deleted.** `agy` stores them under the signed-in
  user's own data directory; `state_dir` holds only the id. Destroying a
  session leaves its conversation for `agy conversations clean`.
- **`plan` in print mode.** With `permission_mode = "plan"`, `agy` 1.5.22
  made no file change and ran no shell command, and the turn still
  succeeded with a reply saying what it had not done. Treat this as observed
  behavior of that version, not a guarantee.

## Tests

`scripts/*_selftest.sh` run the worker and the activity script against
stand-ins for `agy` and `plect`. `testdata/effects/` and
`testdata/effect-invocations.txt` are the effect's scenarios and recorded
invocations for `go test -tags integration ./app/internal/task`.
