#!/usr/bin/env bash
# Run when the unit-tests job fails in a merge_group run. Cancel every unfinished
# merge_group run whose commit is built on top of this one. This run is not
# cancelled, so the failed job keeps its failure status for the PR author.
#
# With the ALLGREEN grouping strategy, a failed entry leaves the queue and
# GitHub builds every entry behind it again on a new base. So the runs on top
# of the failed commit can never count. GitHub does not cancel them, and they
# hold runners until they finish.
#
# Needs GH_TOKEN with actions: write and contents: read.
set -euo pipefail

repo="$GITHUB_REPOSITORY"
failed_sha="$GITHUB_SHA"

echo "$(date -u +%T) A job failed on $failed_sha." | tee -a "$GITHUB_STEP_SUMMARY"

runs="$(gh api "repos/$repo/actions/runs?event=merge_group&per_page=100" \
  --jq '.workflow_runs[] | select(.status != "completed") | "\(.id) \(.head_sha)"')"

while read -r id sha; do
  if [[ -z "$id" || "$sha" == "$failed_sha" ]]; then
    continue
  fi
  # "ahead" means that failed_sha is an ancestor of sha.
  status="$(gh api "repos/$repo/compare/$failed_sha...$sha" --jq .status)" \
    || continue
  if [[ "$status" == ahead ]]; then
    echo "$(date -u +%T) Run $id on $sha is built on top. Cancel it." \
      | tee -a "$GITHUB_STEP_SUMMARY"
    # The run can finish between the list and the cancel.
    gh run cancel "$id" -R "$repo" || true
  fi
done <<< "$runs"

