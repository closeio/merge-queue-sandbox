#!/usr/bin/env bash
# Run first in a merge_group run. If an entry ahead of this one already
# failed a required check, cancel this run.
#
# The queue keeps building new entries on top of a failed entry until the
# entries ahead of the failed one finish. With the ALLGREEN grouping strategy,
# all of those runs are thrown away. cancel_runs_on_top.sh cancels the runs
# that exist when the job fails. This script catches the runs that start
# later. The cancel step runs only in the unit-tests job.
#
# The commits between the base branch and this commit are the queue commits of
# the entries ahead of this one, one squash commit for each entry.
#
# Needs GH_TOKEN with actions: write, checks: read, and contents: read.
# Usage: scripts/stop_if_parent_failed.sh <base branch>
set -euo pipefail

repo="$GITHUB_REPOSITORY"
base="$1"

# An API error must not fail this step. A failed step fails the job, and the
# job's cancel step then cancels the runs on top of a good commit.
if ! parents="$(gh api "repos/$repo/compare/$base...$GITHUB_SHA" \
  --jq '.commits[:-1][] | .sha')"; then
  echo "::warning::Cannot list the parents of $GITHUB_SHA. Let the run go on."
  exit 0
fi

for sha in $parents; do
  # A cancelled check counts as failed. Only the cancel scripts and the
  # cancel-stale-queue-runs workflow cancel a queue run, and they cancel only
  # runs that cannot merge.
  if ! bad="$(gh api "repos/$repo/commits/$sha/check-runs?per_page=100" \
    --jq '[.check_runs[]
      | select(.name | IN("build", "lint", "unit-tests", "integration-tests", "e2e", "required_status_checks"))
      | select(.conclusion == "failure" or .conclusion == "cancelled")
      | "\(.name)=\(.conclusion)"] | join(" ")')"; then
    echo "::warning::Cannot read the checks on $sha. Skip it."
    continue
  fi
  if [[ -n "$bad" ]]; then
    echo "$(date -u +%T) Parent $sha has $bad. Cancel this run ($GITHUB_RUN_ID)." \
      | tee -a "$GITHUB_STEP_SUMMARY"
    if ! gh run cancel "$GITHUB_RUN_ID" -R "$repo"; then
      echo "::warning::Cannot cancel this run. Let it go on."
      exit 0
    fi
    # Keep the next steps from starting before the cancel lands.
    sleep 60
    exit 1
  fi
done

echo "$(date -u +%T) No parent of $GITHUB_SHA has a failed check." \
  | tee -a "$GITHUB_STEP_SUMMARY"
