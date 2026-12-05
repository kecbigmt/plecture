# rex

The Rex-backed interactive endpoint: a task that creates/tears down a Rex
session, plus the `[terminal]` table (`capture`/`send_text`/`send_keys`/
`pid`) that lets any other plugin's task hook or channel reach it through
`{ terminal = "..." }` without knowing Rex is behind it — see
`docs/design/plugin-boundary-contracts.md`'s Terminal Operation Surface.
It is an alternative to the `tmux` plugin: a workflow uses one or the other
for its pane node.

## Contents

- `config/tasks/pane.toml` — creates/tears down the Rex session an agent
  CLI runs in. Setup finds a session labeled with the plect session's name
  or creates one, and outputs its `session_id` and the agent terminal's
  `block_id`; every other action targets both, never the label (Rex labels
  are not unique) and never the session alone (Rex would pick whichever
  block a person focused last). The agent's block is labeled `plect-pane`
  so a later setup finds it among blocks a person added. A session whose
  `plect-pane` block is gone or has exited is replaced, and two sessions
  sharing the label are refused rather than guessed between.
  - `[health].alive` is true while the agent block's program still runs. A
    Rex session outlives that block while any other block remains, so the
    session existing is not enough.
  - `[health].activity` fingerprints the visible screen, and
    `[terminal].capture` returns it. Rex's own capture includes scrollback,
    so both keep only the terminal's last screenful of lines.
  - `[terminal].send_text` types its operand literally.
    `[terminal].send_keys` takes the tmux-style key tokens consumer plugins
    send (`Enter`, `C-c`, `BSpace`, ...) and rewrites them to Rex's key
    syntax.
  - `[terminal].pid` returns the terminal's root process pid. On Linux that
    is the shell; on macOS Rex starts the shell under `login(1)`, one
    process further up, which consumers that look for the shell's direct
    children do not expect.
  - `cleanup` ends the whole session, including any tab or split a person
    opened in it.

## Grouping sessions as tabs

Unset, the optional `group` input gives every plect session a Rex session of
its own, labeled with the plect session's name. Set, the effect puts the
terminal in a window (tab) labeled with the plect session's name, inside the
Rex session labeled with `group`, creating that Rex session for the first
member. Related sessions, such as a coordinator and the workers it starts,
then show up as tabs of one Rex session:

```toml
[[my_workflow.nodes]]
id     = "pane"
uses   = "official.rex.pane"
inputs = { group = { expr = "session.name.split('/')[0]" } }
```

A new window does not take focus, so a client watching another tab stays on
it. Setup holds a lock per group while it looks for and creates the group's
Rex session, since two concurrent setups would otherwise each create one.
Cleanup closes only the member's own window, and the group's Rex session
stays (empty, if it was the last member) for the next one. The effect
outputs `group` and `window_id` alongside `session_id` and `block_id`.

No executables: every action is inline shell in `pane.toml`, so this plugin
ships config only. It needs `rex` and `jq` on `PATH`.

## Which Rex server

The plugin runs the `rex` CLI without choosing a server, so the CLI's own
resolution applies: `REX_SERVER` when set, otherwise the invoking account's
default server. Set `REX_SERVER` in the environment plect runs in when the
sessions should land on a specific server, such as the one a remote Rex
client connects to.

## Install

```bash
plect catalog add official git+https://github.com/kecbigmt/plecture --subdir plugins --revision <tag-or-commit>
plect plugin add official/rex
```

## Not included

- `[terminal].attach`: Rex has no in-terminal attach. Open the session from
  a Rex client, where it is listed under the plect session's name; `plect
  attach` reports that the endpoint declares no attach verb.
- Which agent CLI runs inside the session, and how it launches/submits/
  reads readiness — a consumer plugin's concern (`claude`, `codex`),
  composed via `{ terminal = "..." }`.
