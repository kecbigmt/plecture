#!/usr/bin/env bash
# Exercises each verb against a stand-in `plect` that logs its arguments.
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
activity="$here/agy-agent-activity"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

export XDG_STATE_HOME="$tmp/xdg-state"
export PLECT_SESSION_NAME="selftest/session-1"
session="$PLECT_SESSION_NAME"
state_dir="$tmp/state"
mkdir -p "$state_dir/log" "$tmp/bin"

cat > "$tmp/bin/plect" <<'EOF_PLECT'
#!/usr/bin/env bash
printf '%s\0' "$@" > "$PLECT_ARGV_NUL"
printf '%s\n' "$*" >> "$PLECT_CALLS"
[ ! -f "$PLECT_FAIL" ]
EOF_PLECT
chmod +x "$tmp/bin/plect"
export PATH="$tmp/bin:$PATH"
export PLECT_CALLS="$tmp/calls"
export PLECT_ARGV_NUL="$tmp/argv-nul"
export PLECT_FAIL="$tmp/fail"
: > "$PLECT_CALLS"

fail=0
check() {
  if [ "$3" = "$2" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: got '$3', want '$2'" >&2
    fail=1
  fi
}
field() { "$activity" probe "$session" "$state_dir" | jq -r "$1"; }

# --- probe ---------------------------------------------------------------------
check "a session with no boundary and no log reports no evidence" "" "$("$activity" probe "$session" "$state_dir")"
if "$activity" probe "" 2>/dev/null; then
  echo "FAIL a probe without a session name succeeded" >&2
  fail=1
else
  echo "ok   a probe without a session name fails"
fi

"$activity" working
check "a turn's start sets the working status" "state set-message $session working" "$(tail -n 1 "$PLECT_CALLS")"
check "a turn in progress does not expect silence" "false" "$(field .silence_expected)"
started="$(field .fingerprint)"

printf 'one line\n' > "$state_dir/log/1.jsonl"
grown="$(field .fingerprint)"
check "a growing turn log changes the fingerprint between boundaries" "true" "$([ "$grown" != "$started" ] && echo true)"
check "the fingerprint names the turn log and its size" "boundary=working:1|log=1.jsonl:9" "$grown"

"$activity" waiting
check "a turn's end clears the status" "state set-message $session " "$(tail -n 1 "$PLECT_CALLS")"
check "a finished turn expects silence" "true" "$(field .silence_expected)"
check "each boundary advances the fingerprint" "boundary=waiting:2|log=1.jsonl:9" "$(field .fingerprint)"

touch "$PLECT_FAIL"
"$activity" working
check "a boundary is recorded even when the status write fails" "boundary=working:3|log=1.jsonl:9" "$(field .fingerprint)"
rm -f "$PLECT_FAIL"

"$activity" reset "$session"
check "a reset drops the boundary record and keeps the log evidence" "boundary=|log=1.jsonl:9" "$(field .fingerprint)"

# --- reply ---------------------------------------------------------------------
jq -n '{last_assistant_message: "first line\nsecond\n\n", turn_id: "batch-7"}' | "$activity" reply
mapfile -d '' argv < "$PLECT_ARGV_NUL"
want=(event publish "$session" --type plect.message --summary "first line" --body $'first line\nsecond\n\n'
  --meta "message_id=$session/batch-7" --meta message_id_origin=synthetic --meta role=assistant --meta source=agy --meta turn_id=batch-7)
check "a reply is published with its trailing newlines under the batch's id" "$(printf '%q ' "${want[@]}")" "$(printf '%q ' "${argv[@]}")"

: > "$PLECT_CALLS"
jq -n '{last_assistant_message: "", turn_id: "batch-8"}' | "$activity" reply
check "an empty reply publishes nothing" "" "$(cat "$PLECT_CALLS")"

touch "$PLECT_FAIL"
status=0
jq -n '{last_assistant_message: "text", turn_id: "batch-9"}' | "$activity" reply || status=$?
check "a failed publication is reported to the caller" "1" "$status"
rm -f "$PLECT_FAIL"

status=0
jq -n '{last_assistant_message: "text"}' | "$activity" reply 2>/dev/null || status=$?
check "a reply without a batch id is refused" "1" "$status"

[ "$fail" -eq 0 ] || exit 1
echo "agy-agent-activity selftest passed"
