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
  or creates one, and outputs its `session_id`; every other action targets
  that id, never the label, because Rex labels are not unique. A labeled
  session whose terminal has exited is replaced, and two sessions sharing
  the label are refused rather than guessed between.
  - `[health].alive` is true while the terminal's program still runs. A Rex
    session outlives its shell, so the session existing is not enough.
  - `[health].activity` fingerprints the visible screen, and
    `[terminal].capture` returns it. Rex's own capture includes scrollback,
    so both keep only the terminal's last screenful of lines.
  - `[terminal].send_text` types its operand literally.
    `[terminal].send_keys` takes the tmux-style key tokens consumer plugins
    send (`Enter`, `C-c`, `BSpace`, ...) and rewrites them to Rex's key
    syntax.
  - `[terminal].pid` returns the terminal's root process pid.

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
