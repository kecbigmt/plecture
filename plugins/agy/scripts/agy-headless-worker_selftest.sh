#!/usr/bin/env bash
# Runs the worker as a real background process against a stand-in `agy` and
# a stand-in `plect` that replays core's inbox contract (one outstanding
# batch, a delivery count, parking after three deliveries).
set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
worker="$here/agy-headless-worker"
activity="$here/agy-agent-activity"
tmp="$(mktemp -d)"

fail=0
worker_pid=""
stop_worker() {
  if [ -n "$worker_pid" ]; then
    kill "$worker_pid" 2>/dev/null || true
    wait "$worker_pid" 2>/dev/null || true
    worker_pid=""
  fi
}
# A child the worker forked just before the signal can still be writing into
# $tmp, so the removal is retried once.
cleanup() {
  stop_worker
  rm -rf "$tmp" 2>/dev/null || { sleep 0.3; rm -rf "$tmp"; }
}
trap cleanup EXIT

bin_dir="$tmp/bin"
mkdir -p "$bin_dir"

# $STUB_MODE_FILE is read on every invocation, because the worker is forked
# before a test queues a turn. Modes: ok; fail (exit 1, no conversation);
# cut (a conversation id, then exit 3 with no result); soft-error (exit 0
# with an ERROR result); stray (an empty top-level id, and JSON lines that
# are not objects around the result).
cat > "$bin_dir/agy" <<'EOF_AGY'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_ARGV"
printf '%s\0' "$@" > "$STUB_ARGV_NUL"
prompt="${*: -1}"
printf '%s' "${prompt#-p=}" > "$STUB_PROMPT_FILE"
[ -n "${STUB_HEALTH_FILE:-}" ] && jq -r '.last_exit_code // "missing"' "$STUB_HEALTH_FILE" >> "$STUB_HEALTH_LOG" 2>/dev/null
conversation=""
prev=""
for arg in "$@"; do
  [ "$prev" = "--conversation" ] && conversation="$arg"
  prev="$arg"
done
id="${conversation:-stub-conversation-1}"
mode="$(cat "$STUB_MODE_FILE" 2>/dev/null || true)"
export STUB_MODE="$mode"
if [ "$mode" = fail ]; then
  echo '{"event":"result","result":{"conversation_id":"","status":"ERROR","response":"","error":"stub failure"}}'
  exit 1
fi
init_id="$id"
[ "$mode" = stray ] && init_id=""
jq -nc --arg id "$init_id" '{event: "init", conversation_id: $id, init: {model: "stub"}}'
[ "$mode" = cut ] && exit 3
if [ -f "$STUB_PAUSE_TURN" ]; then
  [ -f "$STUB_IGNORE_TERM" ] && trap '' TERM
  printf '%s' "$$" > "$STUB_CHILD_PID"
  touch "$STUB_IN_TURN"
  while [ -f "$STUB_PAUSE_TURN" ]; do sleep 0.1; done
fi
echo 'not json: a stray line the worker must skip'
[ "$mode" = stray ] && printf '%s\n' 42 '"note"' '[]'
status=SUCCESS
[ "$mode" = soft-error ] && status=ERROR
jq -nc --arg id "$id" --arg status "$status" --rawfile response "$STUB_REPLY_FILE" \
  '{event: "result", result: {conversation_id: $id, status: $status, response: $response}}
   + (if env.STUB_MODE == "stray" then {conversation_id: ""} else {} end)'
[ "$mode" = stray ] && printf '%s\n' true '"after"'
exit 0
EOF_AGY
chmod +x "$bin_dir/agy"

cat > "$bin_dir/plect" <<'EOF_PLECT'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$PLECT_CALLS"
box="${FAKE_INBOX:?}"
case "$1 $2" in
  "inbox take")
    if [ -f "$box/batch.json" ] && [ "$(jq '.deliveries' "$box/batch.json")" -ge 3 ]; then
      jq -r '.batch' "$box/batch.json" >> "$box/parked"
      rm -f "$box/batch.json"
    fi
    if [ ! -f "$box/batch.json" ]; then
      if ! ls "$box/pending"/*.json >/dev/null 2>&1; then
        sleep 0.2
        exit 0
      fi
      n=$(($(cat "$box/seq" 2>/dev/null || echo 0) + 1))
      echo "$n" > "$box/seq"
      jq -sc --arg id "batch-$n" '{batch: $id, deliveries: 0, events: .}' "$box/pending"/*.json > "$box/batch.tmp"
      rm -f "$box/pending"/*.json
      mv "$box/batch.tmp" "$box/batch.json"
    fi
    jq -c '.deliveries += 1' "$box/batch.json" > "$box/batch.tmp" && mv "$box/batch.tmp" "$box/batch.json"
    cat "$box/batch.json"
    ;;
  "inbox ack")
    [ -f "$PLECT_FAIL_ACK" ] && exit 1
    [ "$(jq -r '.batch' "$box/batch.json" 2>/dev/null)" = "$4" ] || exit 1
    rm -f "$box/batch.json"
    echo "$4" >> "$box/acked"
    ;;
  "state set-message")
    if [ "$4" = "working" ]; then
      [ -f "$PLECT_FAIL_WORKING_ONCE" ] && { rm -f "$PLECT_FAIL_WORKING_ONCE"; exit 1; }
      [ -f "$PLECT_FAIL_WORKING" ] && exit 1
    fi
    ;;
  "event publish") [ -f "$PLECT_FAIL_PUBLISH" ] && exit 1 ;;
esac
true
EOF_PLECT
chmod +x "$bin_dir/plect"

export PATH="$bin_dir:$PATH"
export PLECT_CALLS="$tmp/calls"
export PLECT_SESSION_NAME="selftest/worker-1"
export PLECT_AGENT_ACTIVITY_BIN="$activity"
export PLECT_AGY_MODEL="gemini-4-neon"
export PLECT_AGY_EFFORT="high"
export PLECT_AGY_PERMISSION_MODE="skip-permissions"
export PLECT_AGY_PUBLISH_MESSAGE=true
export XDG_STATE_HOME="$tmp/xdg-state"
export STUB_REPLY_FILE="$tmp/next-reply.txt"
export STUB_ARGV="$tmp/argv"
# One NUL-terminated element per argument of the last invocation, so an
# assertion can see the boundaries "$*" flattens.
export STUB_ARGV_NUL="$tmp/argv-nul"
export PLECT_FAIL_WORKING="$tmp/fail-working"
export PLECT_FAIL_WORKING_ONCE="$tmp/fail-working-once"
export PLECT_FAIL_PUBLISH="$tmp/fail-publish"
export PLECT_FAIL_ACK="$tmp/fail-ack"
export STUB_PAUSE_TURN="$tmp/pause-turn"
export STUB_IGNORE_TERM="$tmp/ignore-term"
export STUB_IN_TURN="$tmp/in-turn"
export STUB_CHILD_PID="$tmp/child-pid"
export STUB_PROMPT_FILE="$tmp/prompt"
export STUB_MODE_FILE="$tmp/mode"
export STUB_HEALTH_FILE=""
export STUB_HEALTH_LOG="$tmp/health-observed"

box=""
state_dir=""

scenario() {
  stop_worker
  box="$tmp/scenario/$1/inbox"
  state_dir="$tmp/scenario/$1/state"
  mkdir -p "$box/pending" "$state_dir"
  : > "$STUB_ARGV"
  : > "$STUB_ARGV_NUL"
  : > "$PLECT_CALLS"
  printf 'ok' > "$STUB_MODE_FILE"
  printf 'done' > "$STUB_REPLY_FILE"
  rm -f "$PLECT_FAIL_WORKING" "$PLECT_FAIL_WORKING_ONCE" "$PLECT_FAIL_PUBLISH" "$PLECT_FAIL_ACK" "$STUB_PAUSE_TURN" "$STUB_IN_TURN" "$STUB_IGNORE_TERM"
  "$activity" reset "$PLECT_SESSION_NAME"
}

start_worker() {
  FAKE_INBOX="$box" "$worker" "$state_dir" 2>> "$tmp/worker.err" &
  worker_pid=$!
}

seq_no=0
hand_over() {
  seq_no=$((seq_no + 1))
  jq -n --arg id "$1" --arg type "$2" --arg body "$3" --arg url "${4-}" \
    '{id: $id, type: $type, source: "selftest", summary: "summary of \($id)", body: $body}
     + (if $url == "" then {} else {metadata: {url: $url}} end)' \
    > "$box/pending/$(printf '%04d' "$seq_no").json"
}

wait_until() {
  local _
  for _ in $(seq 1 "${2:-150}"); do
    eval "$1" && return 0
    sleep 0.1
  done
  return 1
}

acked() { [ -f "$box/acked" ] && [ "$(wc -l < "$box/acked")" -ge "$1" ]; }
# A pass has ended once the worker takes again after its acknowledgement.
finished() {
  acked "$1" && awk '/^inbox ack /{a=NR} /^inbox take /{t=NR} END{exit !(a && t > a)}' "$PLECT_CALLS"
}
# A prompt spans several lines of the argv log, so invocations are counted
# by the line each one starts with.
invocations() { grep -c '^--output-format ' "$STUB_ARGV" || true; }
calls() { grep -c -- "$1" "$PLECT_CALLS" || true; }
deliveries() { jq '.deliveries' "$box/batch.json" 2>/dev/null || echo 0; }
last_status() { grep '^state set-message ' "$PLECT_CALLS" | tail -n 1; }
argv=()
last_argv() { mapfile -d '' argv < "$STUB_ARGV_NUL"; }

check() {
  if eval "$2"; then
    echo "ok   $1"
  else
    echo "FAIL $1" >&2
    fail=1
  fi
}
must() { wait_until "$1" "${3:-150}" || { echo "FAIL $2" >&2; fail=1; }; }

# The publish call's body can hold newlines, so it is cut out of the call
# log by the calls around it rather than read as one line.
extract_publish() {
  awk '
    /^event publish/ { capturing=1 }
    capturing && !/^event publish/ && (/^state set-message/ || /^tick/ || /^inbox/) { exit }
    capturing { print }
  ' "$PLECT_CALLS"
}

# --- flags, conversation and reply ---------------------------------------------
scenario turn
printf 'paragraph one\n\n' > "$STUB_REPLY_FILE"
start_worker
hand_over t1 user.emit "turn one"
must 'finished 1' "turn one was never acknowledged"
last_argv
if [ "${#argv[@]}" -eq 8 ] &&
   [ "${argv[*]:0:7}" = "--output-format stream-json --model gemini-4-neon --effort high --dangerously-skip-permissions" ] &&
   [[ "${argv[7]}" == "-p=Consider and answer every numbered entry"*"turn one"* ]]; then
  echo "ok   a first turn carries the model, effort and permission flags and one -p=<prompt> argument"
else
  printf 'FAIL first turn argv: %s\n' "$(printf '%q ' "${argv[@]}")" >&2
  fail=1
fi
got="$(extract_publish)"
if [[ "$got" == $'event publish selftest/worker-1 --type plect.message --summary paragraph one --body paragraph one\n\n --meta message_id=selftest/worker-1/batch-1 --meta message_id_origin=synthetic --meta role=assistant --meta source=agy --meta turn_id=batch-1'* ]]; then
  echo "ok   a reply reaches plect.message byte for byte under the batch's id"
else
  printf 'FAIL reply capture: got %q\n' "$got" >&2
  fail=1
fi
check "the first turn records the conversation it started" '[ "$(cat "$state_dir/conversation_id")" = "stub-conversation-1" ]'
: > "$PLECT_CALLS"
hand_over t2 user.emit "turn two"
must 'finished 2' "turn two was never acknowledged"
last_argv
check "a later turn resumes that conversation and still names the model" \
  '[ "${argv[*]:0:9}" = "--output-format stream-json --model gemini-4-neon --effort high --dangerously-skip-permissions --conversation stub-conversation-1" ]'
check "a later batch publishes under its own message id" 'extract_publish | grep -q -- "--meta message_id=selftest/worker-1/batch-2"'
check "a turn ticks after its acknowledgement" '[ "$(calls "^tick selftest/worker-1")" -eq 1 ]'
check "the kept reply is dropped after the acknowledgement" '! ls "$state_dir"/reply-* >/dev/null 2>&1'

scenario restart
printf 'earlier-conversation' > "$state_dir/conversation_id"
start_worker
hand_over r1 user.emit "after a restart"
must 'finished 1' "a turn after a restart was never acknowledged"
check "a worker started on an existing state directory resumes its conversation" 'grep -q -- "--conversation earlier-conversation" "$STUB_ARGV"'

scenario modes
export PLECT_AGY_EFFORT="" PLECT_AGY_PERMISSION_MODE="plan"
start_worker
hand_over m1 user.emit "plan turn"
must 'finished 1' "a plan-mode turn was never acknowledged"
last_argv
check "permission_mode plan becomes --mode plan, and an empty effort adds no flag" \
  '[ "${argv[*]:0:6}" = "--output-format stream-json --model gemini-4-neon --mode plan" ] && [ "${#argv[@]}" -eq 7 ]'
scenario no-mode
export PLECT_AGY_PERMISSION_MODE=""
start_worker
hand_over m2 user.emit "default turn"
must 'finished 1' "a default-mode turn was never acknowledged"
last_argv
check "an empty permission_mode adds no flag" '[ "${#argv[@]}" -eq 5 ]'
export PLECT_AGY_EFFORT="high" PLECT_AGY_PERMISSION_MODE="skip-permissions"

scenario no-model
if (unset PLECT_AGY_MODEL; FAKE_INBOX="$box" "$worker" "$state_dir") 2>/dev/null; then
  echo "FAIL a worker without a model started" >&2
  fail=1
else
  check "a worker without a model refuses to start" '[ ! -e "$state_dir/ready" ]'
fi

# --- one batch, one prompt -----------------------------------------------------
scenario prompt
hand_over a user.emit "first body"
hand_over b github.pull_request "" "https://example.test/pr/1"
hand_over c user.emit $'end\n\n'
start_worker
must 'finished 1' "a three-event batch was never acknowledged"
check "pending events form one turn" '[ "$(invocations)" -eq 1 ]'
want="$(printf 'Consider and answer every numbered entry in this batch in one turn. Reply once after considering all entries.\n\n[1] id=a type=user.emit source=selftest\n[user.emit] first body\n\n[2] id=b type=github.pull_request source=selftest\n[github.pull_request] summary of b (https://example.test/pr/1)\n\n[3] id=c type=user.emit source=selftest\n[user.emit] end\n\n\n\n'; printf x)"
if [ "$(cat "$STUB_PROMPT_FILE"; printf x)" = "$want" ]; then
  echo "ok   the prompt numbers every event in order and keeps trailing newlines"
else
  printf 'FAIL prompt: got %q\n' "$(cat "$STUB_PROMPT_FILE")" >&2
  fail=1
fi

scenario dash-prompt
printf '%s' '--help {body}' > "$state_dir/message_envelope"
hand_over e user.emit "the body" "https://example.test/x"
start_worker
must 'finished 1' "an enveloped batch was never acknowledged"
last_argv
check "message_envelope shapes each event, and a flag-like prompt stays inside -p=" \
  'grep -qF -- "--help the body" "$STUB_PROMPT_FILE" && [[ "${argv[-1]}" == -p=* ]]'

# --- termination ---------------------------------------------------------------
scenario terminate
touch "$STUB_PAUSE_TURN"
start_worker
hand_over t4 user.emit "turn four"
must '[ -e "$STUB_IN_TURN" ]' "the paused turn never started"
child_pid="$(cat "$STUB_CHILD_PID" 2>/dev/null || true)"
kill -TERM "$worker_pid"
wait "$worker_pid" 2>/dev/null || true
worker_pid=""
if [ -n "$child_pid" ] && wait_until '! kill -0 "$child_pid" 2>/dev/null' 30; then
  echo "ok   terminating the worker mid-turn terminates the running agy"
else
  echo "FAIL agy (pid ${child_pid:-unknown}) outlived its terminated worker" >&2
  fail=1
fi
rm -f "$STUB_PAUSE_TURN"
check "an interrupted batch stays unacknowledged" '[ ! -e "$box/acked" ] && [ -f "$box/batch.json" ]'
: > "$STUB_ARGV"
start_worker
must 'finished 1' "an interrupted batch was not delivered again"
check "a restarted worker resumes the interrupted turn's conversation and acknowledges once" \
  'grep -q -- "--conversation stub-conversation-1" "$STUB_ARGV" && [ "$(cat "$box/acked")" = "batch-1" ]'

scenario slow-term
touch "$STUB_PAUSE_TURN" "$STUB_IGNORE_TERM"
start_worker
hand_over st1 user.emit "slow to stop"
must '[ -e "$STUB_IN_TURN" ]' "the paused turn never started"
child_pid="$(cat "$STUB_CHILD_PID")"
kill -TERM "$worker_pid"
must '[ -s "$state_dir/conversation_id" ]' "a worker waiting on an agy that ignores TERM did not record its conversation" 30
kill -KILL "$worker_pid" 2>/dev/null || true
wait "$worker_pid" 2>/dev/null || true
worker_pid=""
kill -KILL "$child_pid" 2>/dev/null || true
check "the conversation survives a KILL that interrupts the wait for agy" '[ "$(cat "$state_dir/conversation_id" 2>/dev/null)" = "stub-conversation-1" ]'

scenario idle
start_worker
must '[ -e "$state_dir/ready" ] && [ "$(calls "^inbox take")" -ge 1 ]' "the idle worker never took"
idle_pid="$worker_pid"
kill -TERM "$idle_pid"
if wait_until '! kill -0 "$idle_pid" 2>/dev/null' 30; then
  echo "ok   terminating an idle worker stops it while it waits on the inbox"
else
  echo "FAIL an idle worker ignored TERM" >&2
  fail=1
fi
wait "$idle_pid" 2>/dev/null || true
worker_pid=""

# --- working status --------------------------------------------------------------
scenario status
touch "$PLECT_FAIL_WORKING"
start_worker
hand_over s1 user.emit "status turn"
wait_until 'jq -e ".last_exit_code == 1" "$state_dir/health.json" >/dev/null 2>&1' || true
sleep 1.5
check "a failed working status write starts no turn and reports failure" '[ "$(invocations)" -eq 0 ] && jq -e ".last_exit_code == 1" "$state_dir/health.json" >/dev/null'
check "a failed working status write does not take the batch again" '[ "$(deliveries)" -eq 1 ]'
rm -f "$PLECT_FAIL_WORKING"
must 'finished 1' "the held batch never ran"
check "the held batch runs once the status write succeeds" '[ "$(invocations)" -eq 1 ]'

scenario status-once
export STUB_HEALTH_FILE="$state_dir/health.json"
: > "$STUB_HEALTH_LOG"
touch "$PLECT_FAIL_WORKING_ONCE"
start_worker
hand_over s2 user.emit "retried status"
must 'finished 1' "a batch behind a retried status write never ran"
check "health passes during a turn that follows a retried working write" '[ "$(cat "$STUB_HEALTH_LOG")" = "0" ]'

# --- failed turns ------------------------------------------------------------------
scenario poison
: > "$STUB_HEALTH_LOG"
export STUB_HEALTH_FILE="$state_dir/health.json"
printf 'fail' > "$STUB_MODE_FILE"
start_worker
hand_over p1 user.emit "poison turn"
must 'jq -e ".last_exit_code != 0" "$state_dir/health.json" >/dev/null 2>&1' "a failed turn never reported failing health"
check "a failed turn is not acknowledged and records no conversation" '[ ! -e "$box/acked" ] && [ ! -e "$state_dir/conversation_id" ]'
must '[ -s "$box/parked" ]' "a failing batch was never given up" 250
check "a failing batch is run once per delivery and no more" '[ "$(grep -c "poison turn" "$STUB_ARGV")" -eq 3 ]'
check "health recovers before every retry of the agent" '[ "$(sort -u "$STUB_HEALTH_LOG")" = "0" ]'
printf 'ok' > "$STUB_MODE_FILE"
hand_over p2 user.emit "after poison"
must 'finished 1' "a parked batch blocked newer work"
check "the worker moves on to the next batch after core parks one" '[ "$(cat "$box/acked")" = "batch-2" ]'
export STUB_HEALTH_FILE=""

scenario cut
printf 'cut' > "$STUB_MODE_FILE"
start_worker
hand_over c1 user.emit "cut turn"
must '[ "$(deliveries)" -ge 2 ]' "a cut-off turn was not delivered again"
check "a turn cut off after it created a conversation records that conversation" '[ "$(cat "$state_dir/conversation_id" 2>/dev/null)" = "stub-conversation-1" ]'
printf 'ok' > "$STUB_MODE_FILE"
must 'finished 1' "the cut-off batch was never acknowledged"
check "its next delivery resumes that conversation" 'grep -q -- "--conversation stub-conversation-1" "$STUB_ARGV"'

scenario soft-error
printf 'soft-error' > "$STUB_MODE_FILE"
start_worker
hand_over e1 user.emit "soft error turn"
must '[ "$(deliveries)" -ge 2 ]' "a turn with an ERROR result was not delivered again"
check "a zero exit with an ERROR result is a failed turn" '[ ! -e "$box/acked" ] && [ "$(calls "^event publish")" -eq 0 ]'

scenario stray
printf 'stray' > "$STUB_MODE_FILE"
printf 'stray reply' > "$STUB_REPLY_FILE"
start_worker
hand_over sj1 user.emit "stray lines"
must 'finished 1' "a turn with stray JSON lines was never acknowledged"
check "JSON lines that are not objects neither fail a turn nor run it again" '[ "$(invocations)" -eq 1 ] && extract_publish | grep -q -- "--body stray reply"'
check "an empty top-level conversation id falls back to the result's" '[ "$(cat "$state_dir/conversation_id")" = "stub-conversation-1" ]'

scenario unrenderable
printf '%s' '"not an event"' > "$box/pending/0000.json"
start_worker
must '[ -s "$box/parked" ]' "an unrenderable batch was never given up" 250
check "an unrenderable batch runs no turn and never shows working" '[ "$(invocations)" -eq 0 ] && [ "$(calls "^state set-message selftest/worker-1 working")" -eq 0 ] && jq -e ".last_exit_code == 1" "$state_dir/health.json" >/dev/null'

# --- reply publication -------------------------------------------------------------
scenario publish
touch "$PLECT_FAIL_PUBLISH"
start_worker
hand_over r1 user.emit "publish turn"
must '[ "$(deliveries)" -ge 2 ]' "a batch with a failed publication was not delivered again"
check "a failed reply publication does not acknowledge the batch" '[ ! -e "$box/acked" ] && jq -e ".last_exit_code == 1" "$state_dir/health.json" >/dev/null'
rm -f "$PLECT_FAIL_PUBLISH"
must 'finished 1' "the reply publication was not retried"
check "a publication retry does not run the agent again" '[ "$(invocations)" -eq 1 ]'
check "a publication retry leaves the status cleared" '[ "$(last_status)" = "state set-message selftest/worker-1 " ]'

scenario ack
touch "$PLECT_FAIL_ACK"
start_worker
hand_over k1 user.emit "ack turn"
must '[ "$(deliveries)" -ge 2 ]' "a batch with a failed acknowledgement was not delivered again"
rm -f "$PLECT_FAIL_ACK"
must 'finished 1' "the acknowledgement was not retried"
check "an acknowledgement retry neither runs the agent nor publishes again" '[ "$(invocations)" -eq 1 ] && [ "$(calls "^event publish")" -eq 1 ]'
check "an acknowledgement retry leaves the status cleared" '[ "$(last_status)" = "state set-message selftest/worker-1 " ]'

scenario opt-out
export PLECT_AGY_PUBLISH_MESSAGE=false
start_worker
hand_over o1 user.emit "quiet turn"
must 'finished 1' "an opted-out batch was never acknowledged"
check "a runtime that publishes no reply still acknowledges its batch" '[ "$(invocations)" -eq 1 ] && [ "$(calls "^event publish")" -eq 0 ]'
export PLECT_AGY_PUBLISH_MESSAGE=true

stop_worker
if [ "$fail" -ne 0 ]; then
  echo "--- worker stderr ---" >&2
  cat "$tmp/worker.err" >&2 || true
  exit 1
fi
echo "agy-headless-worker selftest passed"
