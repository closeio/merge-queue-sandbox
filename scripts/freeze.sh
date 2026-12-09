#!/usr/bin/env bash
# Stand-in for a merge freeze tool. Writes freeze.json on the
# `freeze-state` branch, which scripts/freeze_status.sh reads.
#
#   scripts/freeze.sh on "reason"      freeze master
#   scripts/freeze.sh off              unfreeze master (clears unblocked PRs)
#   scripts/freeze.sh unblock 12 [13]  let these PRs merge during the freeze
#   scripts/freeze.sh status           print the state
#
# Needs gh with push access. Uses the REST API only.
set -euo pipefail

repo="${REPO:-closeio/merge-queue-sandbox}"
branch="${BRANCH:-master}"
state_branch="${FREEZE_STATE_BRANCH:-freeze-state}"
cmd="${1:-status}"
shift || true

if [[ "$cmd" == status ]]; then
  exec "$(dirname "$0")/freeze_status.sh" "$branch"
fi

# Make sure the state branch exists, starting from master.
if ! gh api "repos/$repo/git/ref/heads/$state_branch" > /dev/null 2>&1; then
  sha="$(gh api "repos/$repo/git/ref/heads/master" --jq .object.sha)"
  gh api -X POST "repos/$repo/git/refs" -f "ref=refs/heads/$state_branch" \
    -f "sha=$sha" > /dev/null
fi

file_sha=''
current='{}'
if meta="$(gh api "repos/$repo/contents/freeze.json?ref=$state_branch" 2>/dev/null)"; then
  file_sha="$(jq -r .sha <<< "$meta")"
  current="$(jq -r .content <<< "$meta" | base64 --decode)"
fi

user="$(gh api user --jq .login)"
now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
case "$cmd" in
  on)
    next="$(jq --arg b "$branch" --arg note "${1:-}" --arg u "$user" --arg t "$now" \
      '.[$b] = {frozen: true, note: $note, frozen_by: $u, frozen_at: $t,
                unblocked_prs: (.[$b].unblocked_prs // [])}' <<< "$current")" ;;
  off)
    next="$(jq --arg b "$branch" \
      '.[$b] = {frozen: false, unblocked_prs: []}' <<< "$current")" ;;
  unblock)
    (( $# )) || { echo "unblock needs PR numbers" >&2; exit 2; }
    prs="$(printf '%s\n' "$@" | jq -s 'map(tonumber)')"
    next="$(jq --arg b "$branch" --argjson prs "$prs" \
      '.[$b].unblocked_prs = ((.[$b].unblocked_prs // []) + $prs | unique)
       | .[$b].frozen //= false' <<< "$current")" ;;
  *) echo "Unknown command: $cmd" >&2; exit 2 ;;
esac

args=(-X PUT "repos/$repo/contents/freeze.json"
  -f "message=freeze: $cmd $* ($branch)" -f "branch=$state_branch"
  -f "content=$(base64 <<< "$next" | tr -d '\n')")
[[ -n "$file_sha" ]] && args+=(-f "sha=$file_sha")
gh api "${args[@]}" > /dev/null
jq -c --arg b "$branch" '.[$b]' <<< "$next"
