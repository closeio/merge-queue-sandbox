#!/usr/bin/env bash
# Print the merge freeze state of a branch as JSON:
# {"frozen": bool, "unblocked_prs": [int], "note": str, ...}.
#
# Sources, first match wins:
#   FREEZE_STATUS_FILE   a local JSON file (tests).
#   otherwise            freeze.json on the `freeze-state` branch of this repo,
#                        written by scripts/freeze.sh.
#
# A missing freeze.json means "not frozen". Any other error exits non-zero, so
# a caller can choose to fail closed.
#
# Usage: scripts/freeze_status.sh [branch]
set -euo pipefail

repo="${REPO:-${GITHUB_REPOSITORY:-closeio/merge-queue-sandbox}}"
branch="${1:-master}"
state_branch="${FREEZE_STATE_BRANCH:-freeze-state}"
open='{"frozen": false, "unblocked_prs": []}'

if [[ -n "${FREEZE_STATUS_FILE:-}" ]]; then
  jq -c . "$FREEZE_STATUS_FILE"
else
  if ! out="$(gh api -H 'Accept: application/vnd.github.raw+json' \
      "repos/$repo/contents/freeze.json?ref=$state_branch" 2>&1)"; then
    if [[ "$out" == *"Not Found"* || "$out" == *"404"* ]]; then
      echo "$open"
      exit 0
    fi
    echo "$out" >&2
    exit 1
  fi
  jq -c --arg b "$branch" '.[$b] // {"frozen": false, "unblocked_prs": []}' <<< "$out"
fi
