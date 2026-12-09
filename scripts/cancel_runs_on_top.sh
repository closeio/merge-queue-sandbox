#!/usr/bin/env bash
# Run when a job fails in a merge_group run. Cancel every unfinished
# merge_group run whose commit is built on top of this one, then cancel this
# run.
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

echo "$(date -u +%T) Cancel this run ($GITHUB_RUN_ID)." | tee -a "$GITHUB_STEP_SUMMARY"
# A second failed job in this run gets here too, after the first cancel.
gh run cancel "$GITHUB_RUN_ID" -R "$repo" || true
