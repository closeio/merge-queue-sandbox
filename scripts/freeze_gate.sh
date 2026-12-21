#!/usr/bin/env bash
# Keep a merge freeze in force with a merge queue.
#
# queue mode runs as the last step of the required aggregate check
# (`required_status_checks`) on queue runs. The queue merges a group only when
# that check passes, so:
#   - Not frozen: pass.
#   - Frozen, and the group is one PR that the freeze unblocks: pass. Use
#     "Move to top" (or "jump the queue") so the PR's group holds only itself.
#   - Frozen otherwise: wait and poll. The group keeps its CI result and
#     merges as soon as the freeze ends. At the deadline, fail, so the PR
#     leaves the queue and frees its slot.
# The deadline is the run start plus DEADLINE_MINUTES. The queue's status
# check timeout counts from the start of the run too, and it keeps counting
# while the gate holds. So keep DEADLINE_MINUTES below that timeout: then the
# gate fails first, and the queue removes the PR with `failed_checks`, not
# `checks_timed_out`.
# It reads the freeze state after every other job has passed, so a freeze that
# starts during a long CI run still stops the merge.
#
# deploy mode runs before deploy on master pushes. It closes the window
# between a group passing the gate and the queue merging it: when master is
# frozen and the commit is not from an unblocked PR, it skips the deploy
# (prints deploy=false to GITHUB_OUTPUT). The next master push after the
# freeze deploys everything.
#
# Env (queue): QUEUE_PR_NUMBER, QUEUE_BASE_SHA (empty on a fake queue push:
#   compare against master), HEAD_SHA, DEADLINE_MINUTES (55), POLL_SECONDS
#   (30), GITHUB_RUN_ID.
# Env (deploy): HEAD_SHA.
# Env (tests): GROUP_SIZE, RUN_STARTED_AT (ISO 8601), and COMMIT_PR skip the
#   GitHub lookups.
#
# Usage: scripts/freeze_gate.sh queue|deploy [branch]
set -euo pipefail

mode="$1"
branch="${2:-master}"
repo="${REPO:-${GITHUB_REPOSITORY:-closeio/merge-queue-sandbox}}"
here="$(dirname "$0")"
summary="${GITHUB_STEP_SUMMARY:-/dev/null}"
output="${GITHUB_OUTPUT:-/dev/null}"

status() { "$here/freeze_status.sh" "$branch"; }
is_unblocked() {  # <status json> <pr>
  jq -e --argjson pr "$2" '(.unblocked_prs // []) | map(tonumber) | index($pr)' \
    <<< "$1" > /dev/null
}

case "$mode" in
  queue)
    pr="${QUEUE_PR_NUMBER:?}"
    deadline_minutes="${DEADLINE_MINUTES:-55}"
    poll="${POLL_SECONDS:-30}"
    # The queue squashes, so each PR in a group is one commit on top of the
    # base. A group that holds only this PR has one commit.
    if [[ -n "${GROUP_SIZE:-}" ]]; then
      group_size="$GROUP_SIZE"
    else
      base="${QUEUE_BASE_SHA:-$branch}"
      group_size="$(gh api "repos/$repo/compare/$base...${HEAD_SHA:?}" --jq .ahead_by)"
    fi
    echo "Queue group for PR #$pr holds $group_size commit(s)."

    if [[ -n "${RUN_STARTED_AT:-}" ]]; then
      started_at="$RUN_STARTED_AT"
    elif ! started_at="$(gh api "repos/$repo/actions/runs/${GITHUB_RUN_ID:?}" --jq .run_started_at)"; then
      # The gate starts a few minutes into the run, so this deadline is late
      # by that much.
      echo "::warning::Could not read the run start. Counting the deadline from now."
      started_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    fi
    started="$(jq -rn --arg t "$started_at" '$t | fromdateiso8601')"
    deadline=$(( started + deadline_minutes * 60 ))
    deadline_at="$(jq -rn --argjson t "$deadline" '$t | todate')"
    echo "The run started at $started_at. The freeze deadline is $deadline_at."
    waited=0
    while :; do
      if ! s="$(status)"; then
        echo "::warning::Could not read the freeze state. Retrying."
      elif [[ "$(jq -r .frozen <<< "$s")" != true ]]; then
        if (( waited )); then
          echo "The freeze ended. Merging." | tee -a "$summary"
        else
          echo "$branch is not frozen."
        fi
        exit 0
      elif (( group_size == 1 )) && is_unblocked "$s" "$pr"; then
        echo "$branch is frozen, but PR #$pr is unblocked and alone in its group. Merging." \
          | tee -a "$summary"
        exit 0
      elif (( ! waited )); then
        note="$(jq -r '.note // ""' <<< "$s")"
        msg="$branch is frozen${note:+ ($note)}. Holding this group until the freeze ends, up to $deadline_at (minute $deadline_minutes of the run)."
        if is_unblocked "$s" "$pr"; then
          msg+=" PR #$pr is unblocked, but its group also holds the PRs ahead of it: use Move to top."
        fi
        echo "::notice::$msg"
        echo "$msg" >> "$summary"
        waited=1
      fi
      if (( $(date +%s) >= deadline )); then
        echo "::error::$branch is still frozen at minute $deadline_minutes of the run. Failing, so the queue removes this PR. Add it again after the freeze."
        exit 1
      fi
      sleep "$poll"
    done
    ;;

  deploy)
    sha="${HEAD_SHA:?}"
    if ! s="$(status)"; then
      # Fail open: an outage of the freeze tool must not stop every deploy.
      echo "::warning::Could not read the freeze state. Deploying."
      echo "deploy=true" >> "$output"
      exit 0
    fi
    if [[ "$(jq -r .frozen <<< "$s")" != true ]]; then
      echo "deploy=true" >> "$output"
      exit 0
    fi
    if [[ -n "${COMMIT_PR+x}" ]]; then
      pr="$COMMIT_PR"
    else
      pr="$(gh api "repos/$repo/commits/$sha/pulls" --jq '.[0].number // empty')"
    fi
    if [[ -n "$pr" ]] && is_unblocked "$s" "$pr"; then
      echo "$branch is frozen, but $sha is from unblocked PR #$pr. Deploying." \
        | tee -a "$summary"
      echo "deploy=true" >> "$output"
    else
      echo "::warning::$branch is frozen and $sha is not from an unblocked PR. Skipping deploy. The next push after the freeze deploys it."
      echo "Skipped deploy: $branch is frozen." >> "$summary"
      echo "deploy=false" >> "$output"
    fi
    ;;

  *) echo "Unknown mode: $mode" >&2; exit 2 ;;
esac
