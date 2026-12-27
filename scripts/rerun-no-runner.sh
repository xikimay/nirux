#!/bin/bash
# Runs a Tests or Flake gate run's failed jobs again when GitHub gave them no
# runner and their result is still wanted. Says what it does and why.
# Usage: rerun-no-runner.sh [--dry-run] <run id> <attempt>
set -euo pipefail

dry_run=
if [[ ${1:-} == --dry-run ]]; then
  dry_run=1
  shift
fi
if [[ $# -ne 2 || ! $1 =~ ^[0-9]+$ || ! $2 =~ ^[0-9]+$ ]]; then
  echo "Usage: rerun-no-runner.sh [--dry-run] <run id> <attempt>" >&2
  exit 2
fi
id=$1 attempt=$2
# As many as the merge queue gives a train (MergeQueue.Limits.runnerWaits).
max_reruns=5
repo='repos/{owner}/{repo}'

leave() {
  echo "Not run again: $*."
  exit 0
}

run=$(gh api "$repo/actions/runs/$id/attempts/$attempt")
field() { jq -r "$1" <<<"$run"; }
path=$(field .path)
event=$(field .event)
branch=$(field .head_branch)
sha=$(field .head_sha)
owner=$(field '.head_repository.owner.login // ""')
echo "$(field .name) run $id, attempt $attempt, of $branch at ${sha:0:9}"

case $path in
.github/workflows/tests.yml | .github/workflows/flake-gate.yml) ;;
*) leave "$path is neither Tests nor Flake gate" ;;
esac
[[ $branch != nirux-train/* ]] || leave "the merge queue runs its trains' checks again itself"

# The test of MergeQueue.Job.gotNoRunner, on every job that didn't pass.
failed=$(gh api --paginate "$repo/actions/runs/$id/attempts/$attempt/jobs?per_page=100" --jq '.jobs[]
  | select(.conclusion != "success" and .conclusion != "skipped")
  | [.id, .conclusion == "cancelled" and (.steps | length) == 0 and (.runner_id // 0) == 0 and (.runner_name // "") == "", .name]
  | @tsv')
[[ -n $failed ]] || leave "every job passed"
while IFS=$'\t' read -r job never_ran name; do
  [[ $never_ran == true ]] || leave "\"$name\" failed or got a runner"
  reason=$(gh api "$repo/check-runs/$job/annotations" --jq '[.[] | select(.annotation_level == "failure") | .message] | join(" ")')
  [[ $reason == *"was not acquired by Runner"* ]] || leave "\"$name\" was cancelled for another reason: ${reason%.}"
  echo "GitHub gave \"$name\" no runner"
done <<<"$failed"

((attempt <= max_reruns)) || leave "$max_reruns reruns got no runner either"

latest_attempt() { gh api "$repo/actions/runs/$id" --jq .run_attempt; }
latest=$(latest_attempt)
[[ $latest == "$attempt" ]] || leave "attempt $latest already started"

trains=$(gh api --paginate "$repo/pulls?state=open&per_page=100" --jq '.[].head | select(.ref | startswith("nirux-train/")) | .sha')
for train in $trains; do
  position=$(gh api "$repo/compare/$sha...$train" --jq .status)
  [[ $position != ahead ]] || leave "a merge train tests this commit"
done

if [[ $event == pull_request ]]; then
  # The rerun would cancel a newer run of the pull request. A label's run skips every job.
  newer=$(gh api "$repo/actions/workflows/${path##*/}/runs?head_sha=$sha&per_page=100" \
    --jq "[.workflow_runs[] | select(.id > $id and .conclusion != \"skipped\") | .id] | max // empty")
  [[ -z $newer ]] || leave "run $newer replaced it"
fi

# Read last: after a push, the rerun would cancel the new commit's run.
pulls=$(gh api --method GET "$repo/pulls" -f state=all -f head="$owner:$branch" --jq ".[] | select(.head.sha == \"$sha\") | .state")
case $pulls in
*open*) ;;
*closed*) leave "its pull request is merged or closed" ;;
*)
  # A flake gate may come before the pull request.
  [[ $event == workflow_dispatch ]] || leave "no pull request is at this commit any more"
  branches=$(gh api "$repo/commits/$sha/branches-where-head" --jq '.[].name')
  grep -qxF -- "$branch" <<<"$branches" || leave "$branch isn't at this commit any more"
  ;;
esac

if [[ -n $dry_run ]]; then
  echo "Would run again: rerun $attempt of $max_reruns"
  exit 0
fi
if ! gh api --method POST "$repo/actions/runs/$id/rerun-failed-jobs" >/dev/null; then
  latest=$(latest_attempt)
  [[ $latest == "$attempt" ]] || leave "attempt $latest started meanwhile"
  exit 1
fi
echo "Running again: rerun $attempt of $max_reruns"
