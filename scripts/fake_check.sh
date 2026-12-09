#!/usr/bin/env bash
# Pretend to be a CI job: sleep, then pass or fail based on files in the repo.
#
# A job fails when:
#   - the job is unit-tests and any group of files under weights/ sums to
#     more than 10. A group is one subdirectory of weights/, or the files
#     directly in weights/. Only the slowest job checks weights, so a failed
#     group is found late, while the entries behind it are still running.
#   - fail/<job name> exists (a file, or a directory with files in it).
#   - the run is a merge_group run and the queue commit itself adds a file
#     under flaky/<job name>/. That is true only at the flaky PR's own place
#     in the queue. A later entry has the file too, but its commit does not
#     add it, so it passes. Needs a checkout with fetch-depth 2.
#
# Usage: scripts/fake_check.sh <job name> <base sleep seconds>
set -euo pipefail

job="$1"
base_sleep="${2:-30}"
limit=10

jitter=$(( base_sleep / 3 + 1 ))
sleep_for=$(( base_sleep + RANDOM % jitter ))
echo "Sleeping ${sleep_for}s to look like real work."
sleep "$sleep_for"

status=0

if [[ -e "fail/$job" ]]; then
  echo "::error::fail/$job exists, so $job fails."
  status=1
fi

if [[ "${GITHUB_EVENT_NAME:-}" == merge_group ]] \
  && git diff --name-only --diff-filter=A HEAD^ HEAD -- "flaky/$job/" | grep -q .; then
  echo "::error::this queue commit adds flaky/$job/, so $job fails here."
  status=1
fi

declare -A sums=()
declare -A names=()
if [[ "$job" == unit-tests && -d weights ]]; then
  while IFS= read -r -d '' f; do
    value="$(tr -d '[:space:]' < "$f")"
    rel="${f#weights/}"
    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
      echo "::error::$f does not hold a whole number: '$value'"
      status=1
      continue
    fi
    # A group is the first directory under weights/, or "." for files that
    # sit directly in weights/.
    if [[ "$rel" == */* ]]; then group="${rel%%/*}"; else group="."; fi
    sums[$group]=$(( ${sums[$group]:-0} + 10#$value ))
    names[$group]="${names[$group]:-}${names[$group]:+ }$rel"
  done < <(find weights -type f ! -name '.gitkeep' -print0 | sort -z)
fi

for group in "${!sums[@]}"; do
  total="${sums[$group]}"
  echo "weights group '$group': sum $total (${names[$group]})"
  if (( total > limit )); then
    echo "::error::weights group '$group' sums to $total, over $limit."
    status=1
  fi
done

if (( status == 0 )); then
  echo "$job passed."
fi
exit "$status"
