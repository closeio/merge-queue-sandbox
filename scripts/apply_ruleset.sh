#!/usr/bin/env bash
# Create or update a ruleset from a JSON file, matched by its name. Needs repo
# admin.
#
#   scripts/apply_ruleset.sh                            rulesets/master.json
#   scripts/apply_ruleset.sh rulesets/merge-queue.json
#
# The merge queue rule is in its own ruleset, so it can be turned off without
# losing the required checks.
set -euo pipefail

repo="${REPO:-closeio/merge-queue-sandbox}"
file="${1:-$(dirname "$0")/../rulesets/master.json}"
name="$(jq -r .name "$file")"

id="$(gh api "repos/$repo/rulesets" \
  --jq ".[] | select(.name == \"$name\" and .source_type == \"Repository\") | .id")"

if [[ -n "$id" ]]; then
  gh api -X PUT "repos/$repo/rulesets/$id" --input "$file" --jq '.id'
  echo "Updated ruleset $id."
else
  gh api -X POST "repos/$repo/rulesets" --input "$file" --jq '.id'
  echo "Created ruleset."
fi
