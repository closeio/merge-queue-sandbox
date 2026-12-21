# merge-queue-sandbox

A sandbox for testing GitHub's merge queue with fake CI.

## Fake CI

`.github/workflows/ci.yml` has five required checks: `lint`, `unit-tests`,
`integration-tests`, `e2e`, and `required_status_checks` (the aggregate).
Each job sleeps, then runs `scripts/fake_check.sh`, which fails the job when:

- the job is `unit-tests` and a group of files under `weights/` sums to more
  than 10. A group is one subdirectory of `weights/`, or the files directly in
  `weights/`. Each file holds one whole number. Only the slowest job checks
  weights, so a failed group is found late, while the entries behind it are
  still running.
- `fail/<job name>` exists, as a file or a directory.
- the run is a `merge_group` run and the queue commit itself adds a file under
  `flaky/<job name>/`. That is true only at the flaky PR's own place in the
  queue, so the PR passes inside a later entry's group.

Each PR adds its own new file, so PRs never have a git conflict. Two PRs can
still break each other once they are combined. That is what the queue must
catch.

`.github/workflows/push-probe.yml` runs on a push to a `gh-readonly-queue/`
branch. It shows if GitHub sends that push event.

`.github/workflows/queue-removal.yml` runs on `pull_request_target` with the
activity type `dequeued`, so it always runs the copy on `master`. It prints
the message that would tell the PR's author that the queue removed the PR:
the author, the PR link, the reason, and the failed run. Nothing is sent.

## Test PRs

```sh
scripts/open_prs.sh --dry-run   # show what would be opened
scripts/open_prs.sh             # 12 clean, 3 pairs, 2 fails = 20 PRs
```

- clean: weight 0. Passes alone and in any group.
- pair: two PRs of weight 6 in the same group. Each passes alone. Together
  they sum to 12 and `unit-tests` fails.
- fail: adds `fail/<job>/...`. That job fails alone and in any group.
- flaky (`--flaky N`, off by default): adds `flaky/unit-tests/...`.
  Passes alone. In the queue it fails at its own place and passes inside a
  later entry's group.

## Rulesets

```sh
scripts/apply_ruleset.sh rulesets/master.json        # required checks
scripts/apply_ruleset.sh rulesets/merge-queue.json   # merge queue
```

The merge queue rule is in its own ruleset, so it can be turned off without
losing the required checks.
