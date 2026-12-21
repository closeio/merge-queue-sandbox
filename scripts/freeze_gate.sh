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
# between a group passing the gate and the queue merging it. The rule:
#   - Skip only a commit that github-merge-queue[bot] pushed after the freeze
#     started (push time against the freeze's frozen_at), unless the commit is
#     from an unblocked PR.
#   - The push time is the timestamp of the repository activity entry whose
#     `after` is the commit. A queue merge is one entry of the type
#     merge_queue_merge, also for a group of many PRs.
#     repository.pushed_at is only a fallback: it is the last push to any
#     branch, so a push to another branch can change it.
#   - Deploy in every other case: a push by a person (a bypass merge, or a
#     post-rollout migration's own merge), a commit that landed before the
#     freeze, and a state that cannot be read (fail open).
# DEPLOY_GUARD_MODE picks what a skip does:
#   log (default)  print "would skip" with the reason, then deploy anyway.
#   enforce        skip the deploy (deploy=false in GITHUB_OUTPUT) and print
#                  the message that would go to Slack. Nothing is sent.
# Every decision and its reason go to the run summary.
#
# Env (queue): QUEUE_PR_NUMBER, QUEUE_BASE_SHA (empty on a fake queue push:
#   compare against master), HEAD_SHA, DEADLINE_MINUTES (55), POLL_SECONDS
#   (30), GITHUB_RUN_ID.
# Env (deploy): HEAD_SHA, ACTOR (the pusher), PUSHED_AT (fallback, epoch
#   seconds or ISO 8601), DEPLOY_GUARD_MODE (log), PUSH_TIME_RETRY_SECONDS
#   (10).
# Env (tests): GROUP_SIZE, RUN_STARTED_AT (ISO 8601), COMMIT_PR, and
#   PUSH_TIME (ISO 8601, empty for "not in the activity") skip the GitHub
#   lookups.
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
    actor="${ACTOR:-}"
    mode="${DEPLOY_GUARD_MODE:-log}"
    if [[ "$mode" != log && "$mode" != enforce ]]; then
      echo "::warning::Unknown DEPLOY_GUARD_MODE '$mode'. Using log."
      mode=log
    fi
    # GitHub sends repository.pushed_at as epoch seconds. Tests can pass
    # ISO 8601.
    to_epoch() {
      if [[ "$1" =~ ^[0-9]+$ ]]; then
        echo "$1"
      else
        jq -rn --arg t "$1" '$t | sub("\\.[0-9]+"; "") | fromdateiso8601'
      fi
    }
    to_iso() { jq -rn --argjson t "$1" '$t | todate'; }
    # Set pushed to the push time of $sha in epoch seconds.
    read_push_time() {
      local t='' attempt
      if [[ -n "${PUSH_TIME+x}" ]]; then
        t="$PUSH_TIME"
      else
        # The entry can be missing for some seconds after the push.
        for (( attempt = 1; attempt <= 5; attempt++ )); do
          if t="$(gh api "repos/$repo/activity?ref=refs/heads/$branch&per_page=100" \
              | jq -r --arg sha "$sha" 'first(.[] | select(.after == $sha) | .timestamp) // empty')" \
              && [[ -n "$t" ]]; then
            break
          fi
          t=''
          if (( attempt < 5 )); then
            sleep "${PUSH_TIME_RETRY_SECONDS:-10}"
          fi
        done
      fi
      if [[ -n "$t" ]] && pushed="$(to_epoch "$t" 2> /dev/null)"; then
        echo "The repository activity has the push of $sha at $t (repository.pushed_at: ${PUSHED_AT:-none})."
        return 0
      fi
      if [[ -n "${PUSHED_AT:-}" ]] && pushed="$(to_epoch "$PUSHED_AT" 2> /dev/null)"; then
        echo "::warning::The repository activity has no push of $sha. Using repository.pushed_at ($(to_iso "$pushed")), the last push to any branch."
        return 0
      fi
      return 1
    }

    decision=deploy
    if ! s="$(status)"; then
      # Fail open: an outage of the freeze tool must not stop every deploy.
      reason="could not read the freeze state"
    elif [[ "$(jq -r .frozen <<< "$s")" != true ]]; then
      reason="$branch is not frozen"
    elif [[ "$actor" != 'github-merge-queue[bot]' ]]; then
      reason="$branch is frozen, but ${actor:-an unknown actor} pushed $sha, not the merge queue"
    elif ! frozen_at="$(jq -r '.frozen_at // empty' <<< "$s")" || [[ -z "$frozen_at" ]] \
        || ! frozen="$(to_epoch "$frozen_at" 2> /dev/null)"; then
      reason="$branch is frozen, but the freeze start is unknown"
    elif ! read_push_time; then
      reason="$branch is frozen, but the push time of $sha is unknown"
    elif (( pushed < frozen )); then
      reason="the merge queue pushed $sha at $(to_iso "$pushed"), before the freeze started at $(to_iso "$frozen")"
    else
      if [[ -n "${COMMIT_PR+x}" ]]; then
        pr="$COMMIT_PR"
      else
        pr="$(gh api "repos/$repo/commits/$sha/pulls" --jq '.[0].number // empty' || true)"
      fi
      if [[ -n "$pr" ]] && is_unblocked "$s" "$pr"; then
        reason="$sha is from unblocked PR #$pr"
      else
        decision=skip
        reason="the merge queue pushed $sha at $(to_iso "$pushed"), after the freeze started at $(to_iso "$frozen")"
      fi
    fi

    if [[ "$decision" == deploy ]]; then
      echo "Deploy guard ($mode): deploy. Reason: $reason." | tee -a "$summary"
      echo "deploy=true" >> "$output"
    elif [[ "$mode" == log ]]; then
      echo "::warning::Deploy guard (log): would skip the deploy. Reason: $reason. Deploying, because the guard only logs."
      echo "Deploy guard (log): would skip. Reason: $reason. Deployed anyway." >> "$summary"
      echo "deploy=true" >> "$output"
    else
      echo "::warning::Deploy guard (enforce): skip the deploy. Reason: $reason."
      echo "Deploy guard (enforce): skip. Reason: $reason." >> "$summary"
      run_url="${GITHUB_SERVER_URL:-https://github.com}/$repo/actions/runs/${GITHUB_RUN_ID:-0}"
      msg="Skipped the deploy of $sha on $branch: $reason. The next push after the freeze deploys it. $run_url"
      echo "Would post to Slack: $msg" | tee -a "$summary"
      echo "deploy=false" >> "$output"
    fi
    ;;

  *) echo "Unknown mode: $mode" >&2; exit 2 ;;
esac
