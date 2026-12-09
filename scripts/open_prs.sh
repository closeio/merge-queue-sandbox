#!/usr/bin/env bash
# Open a batch of PRs against the fake CI, with known expected outcomes.
#
# Every PR adds one new file, so no two PRs have a git conflict. Each run
# gets its own id, so its weight groups never mix with earlier runs.
#
#   clean   weights/<run>-clean/<n> = 0. Passes alone and with anything.
#   pair    weights/<run>-pair<k>/a = 6 and .../b = 6. Each passes alone
#           (6 <= 10), but the two together sum to 12 and fail unit-tests.
#   fail    fail/<job>/<run>-<n>. Fails that one job (and
#           required_status_checks) whatever it is merged with.
#   flaky   flaky/integration-tests/<run>-<n>. Passes alone. In the queue it
#           fails at its own place and passes inside a later entry's group.
#           Off by default.
#
# Defaults give 20 PRs: 12 clean, 3 pairs (6 PRs) and 2 fails.
#
# Usage: scripts/open_prs.sh [--clean N] [--pairs N] [--fails N] [--flaky N]
#                            [--dry-run]
# Needs gh, signed in with push access. Uses the REST API only, so no local
# checkout is touched.
set -euo pipefail

repo="${REPO:-closeio/merge-queue-sandbox}"
base="${BASE:-master}"
clean=12
pairs=3
fails=2
flaky=0
dry_run=0

while (( $# )); do
  case "$1" in
    --clean) clean="$2"; shift 2 ;;
    --pairs) pairs="$2"; shift 2 ;;
    --fails) fails="$2"; shift 2 ;;
    --flaky) flaky="$2"; shift 2 ;;
    --dry-run) dry_run=1; shift ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
done

fail_jobs=(lint unit-tests integration-tests e2e)
run_id="$(date -u +%Y%m%d%H%M%S)"
base_sha="$(gh api "repos/$repo/git/ref/heads/$base" --jq .object.sha)"
opened=0

open_pr() {
  local slug="$1" path="$2" content="$3" title="$4" expect="$5"
  local branch="mq-test/$run_id/$slug"
  local body
  body="$(printf 'Run `%s`. Adds `%s` with `%s`.\n\nExpected: %s\n' \
    "$run_id" "$path" "$content" "$expect")"

  if (( dry_run )); then
    printf '%-34s %-45s %s\n' "$branch" "$path" "$expect"
    return
  fi

  gh api -X POST "repos/$repo/git/refs" \
    -f ref="refs/heads/$branch" -f sha="$base_sha" --silent
  gh api -X PUT "repos/$repo/contents/$path" \
    -f message="$title" -f branch="$branch" \
    -f content="$(printf '%s\n' "$content" | base64 | tr -d '\n')" --silent
  gh api -X POST "repos/$repo/pulls" \
    -f title="$title" -f head="$branch" -f base="$base" -f body="$body" \
    --jq '"#\(.number) \(.title)"'
  opened=$(( opened + 1 ))
}

for (( i = 1; i <= clean; i++ )); do
  open_pr "clean-$i" "weights/$run_id-clean/$i" 0 \
    "[$run_id] clean $i" "passes alone and in any group."
done

for (( k = 1; k <= pairs; k++ )); do
  for side in a b; do
    open_pr "pair$k-$side" "weights/$run_id-pair$k/$side" 6 \
      "[$run_id] pair $k$side (weight 6)" \
      "passes alone. Fails unit-tests when combined with pair $k's other PR."
  done
done

for (( i = 1; i <= fails; i++ )); do
  job="${fail_jobs[$(( (i - 1) % ${#fail_jobs[@]} ))]}"
  open_pr "fail-$i" "fail/$job/$run_id-$i" 1 \
    "[$run_id] fail $job" \
    "$job and required_status_checks fail, alone or in any group."
done

for (( i = 1; i <= flaky; i++ )); do
  open_pr "flaky-$i" "flaky/integration-tests/$run_id-$i" 1 \
    "[$run_id] flaky $i" \
    "passes alone. Fails at its own place in the queue, passes in a later group."
done

if (( dry_run )); then
  echo "Dry run for $run_id: nothing was created."
else
  echo "Run $run_id: opened $opened PRs on $repo."
fi
