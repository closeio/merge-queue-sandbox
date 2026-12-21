#!/usr/bin/env bash
# Local tests for scripts/freeze_gate.sh. No network: the freeze state comes
# from a temp file and the group size and commit PR are given directly.
set -uo pipefail

gate="$(dirname "$0")/freeze_gate.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export FREEZE_STATUS_FILE="$tmp/status.json" POLL_SECONDS=1
failures=0

state() { echo "$1" > "$FREEZE_STATUS_FILE"; }
check() {  # <name> <want exit> <want deploy or -> <cmd...>
  local name="$1" want="$2" want_deploy="$3"; shift 3
  : > "$tmp/out"
  GITHUB_OUTPUT="$tmp/out" "$@" > "$tmp/log" 2>&1
  local got=$? deploy
  deploy="$(sed -n 's/^deploy=//p' "$tmp/out")"
  if [[ "$got" == "$want" && ( "$want_deploy" == - || "$deploy" == "$want_deploy" ) ]]; then
    echo "ok   $name"
  else
    echo "FAIL $name: exit $got (want $want), deploy '$deploy' (want $want_deploy)"
    sed 's/^/     /' "$tmp/log"
    failures=$(( failures + 1 ))
  fi
}
# <pr> <group size> [deadline minutes, default 0] [minutes since run start]
queue() {
  env QUEUE_PR_NUMBER="$1" GROUP_SIZE="$2" DEADLINE_MINUTES="${3:-0}" \
    RUN_STARTED_AT="$(jq -rn --argjson ago "${4:-0}" 'now - $ago * 60 | todate')" \
    "$gate" queue
}
bot='github-merge-queue[bot]'
# <actor> <push time in the activity, empty for none> <commit PR>
# [mode, default log] [repository.pushed_at, default empty]
deploy() {
  env HEAD_SHA=abc ACTOR="$1" PUSH_TIME="$2" COMMIT_PR="$3" \
    DEPLOY_GUARD_MODE="${4:-log}" PUSHED_AT="${5:-}" "$gate" deploy
}
logged() {  # <name> <text the last check must print>
  if ! grep -qF "$2" "$tmp/log"; then
    echo "FAIL $1: the log does not say '$2'"
    sed 's/^/     /' "$tmp/log"
    failures=$(( failures + 1 ))
  fi
}
frozen_at='2026-12-21T10:00:00Z'
before='2026-12-21T09:59:00Z'
after='2026-12-21T10:01:00Z'

state '{"frozen": false, "unblocked_prs": []}'
check "queue: open branch passes" 0 - queue 7 3
check "deploy: open branch deploys" 0 true deploy "$bot" "$after" 7

state '{"frozen": true, "note": "incident", "frozen_at": "'"$frozen_at"'", "unblocked_prs": [7]}'
check "queue: unblocked PR alone passes" 0 - queue 7 1
check "queue: unblocked PR behind others waits, then fails" 1 - queue 7 2
check "queue: blocked PR waits, then fails" 1 - queue 8 1
for mode in log enforce; do
  check "deploy ($mode): person's push during the freeze deploys" 0 true deploy alice "$after" 8 "$mode"
  logged "deploy ($mode): person's push" "deploy. Reason: master is frozen, but alice pushed abc, not the merge queue"
  check "deploy ($mode): queue merge before the freeze start deploys" 0 true deploy "$bot" "$before" 8 "$mode"
  logged "deploy ($mode): queue merge before" "before the freeze started at $frozen_at"
  check "deploy ($mode): queue merge before the freeze start, pushed_at after it, deploys" 0 true deploy "$bot" "$before" 8 "$mode" "$after"
  logged "deploy ($mode): activity wins" "has the push of abc at $before (repository.pushed_at: $after)"
  check "deploy ($mode): not in the activity, pushed_at before the freeze start, epoch time, deploys" 0 true deploy "$bot" "" 8 "$mode" "$(jq -rn --arg t "$before" '$t | fromdateiso8601')"
  logged "deploy ($mode): pushed_at fallback" "Using repository.pushed_at ($before)"
  check "deploy ($mode): unblocked PR merged by the queue after the freeze start deploys" 0 true deploy "$bot" "$after" 7 "$mode"
  logged "deploy ($mode): unblocked PR" "abc is from unblocked PR #7"
done
check "deploy (log): queue merge after the freeze start would skip, deploys" 0 true deploy "$bot" "$after" 8 log
logged "deploy (log): queue merge after" "would skip the deploy. Reason: the merge queue pushed abc at $after, after the freeze started at $frozen_at"
check "deploy (log): queue merge after the freeze start, no PR, would skip, deploys" 0 true deploy "$bot" "$after" "" log
logged "deploy (log): no PR" "would skip"
check "deploy (enforce): queue merge after the freeze start skips" 0 false deploy "$bot" "$after" 8 enforce
logged "deploy (enforce): queue merge after" "Would post to Slack: Skipped the deploy of abc on master"
check "deploy (enforce): queue merge after the freeze start, no PR, skips" 0 false deploy "$bot" "$after" "" enforce
check "deploy (enforce): not in the activity, pushed_at after the freeze start, skips" 0 false deploy "$bot" "" 8 enforce "$after"
logged "deploy (enforce): pushed_at fallback" "::warning::The repository activity has no push of abc"
check "deploy: unknown mode acts as log" 0 true deploy "$bot" "$after" 8 skip-it
logged "deploy: unknown mode" "Unknown DEPLOY_GUARD_MODE"
check "deploy (enforce): no push time in the activity or pushed_at deploys" 0 true deploy "$bot" "" 8 enforce
logged "deploy (enforce): no push time" "the push time of abc is unknown"

state '{"frozen": true, "unblocked_prs": []}'
check "deploy (enforce): freeze without frozen_at deploys" 0 true deploy "$bot" "$after" 8 enforce
logged "deploy (enforce): no frozen_at" "the freeze start is unknown"

state '{"frozen": true, "unblocked_prs": ["7"]}'
check "queue: PR numbers as strings still match" 0 - queue 7 1

state '{"frozen": true, "unblocked_prs": []}'
( sleep 3; echo '{"frozen": false, "unblocked_prs": []}' > "$FREEZE_STATUS_FILE" ) &
check "queue: waits and passes when the freeze ends" 0 - queue 8 2 1
wait

# The deadline counts from the run start, not from the gate step.
state '{"frozen": true, "unblocked_prs": []}'
check "queue: deadline already passed at the gate fails at once" 1 - queue 8 1 55 56
start=$(date +%s)
check "queue: run started 1 minute ago waits until minute 1" 1 - queue 8 1 1 0
elapsed=$(( $(date +%s) - start ))
if (( elapsed < 55 || elapsed > 70 )); then
  echo "FAIL queue: waited ${elapsed}s, want about 60s"
  failures=$(( failures + 1 ))
fi

rm -f "$FREEZE_STATUS_FILE"
check "queue: unreadable state fails closed" 1 - queue 8 1
for mode in log enforce; do
  check "deploy ($mode): unreadable state deploys" 0 true deploy "$bot" "$after" 8 "$mode"
  logged "deploy ($mode): unreadable state" "could not read the freeze state"
done

if (( failures )); then
  echo "$failures failed."
  exit 1
fi
echo "All passed."
