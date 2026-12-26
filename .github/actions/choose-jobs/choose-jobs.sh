#!/usr/bin/env bash
# CI's gate for a workflow that holds a job of checks/ci/after-merge-jobs.json (checks/ci/README.md, "A slow job runs after the merge"). It writes three outputs to GITHUB_OUTPUT:
#
#   pr-jobs=true|false                  whether the jobs the list does not name run
#   after-merge-jobs=[...]              the listed jobs that run, as a JSON array
#   tests=every-merge|promotion|all     the tests that a job with `promotionRun` runs
#
# - The push to dev runs the listed `every-merge` jobs only: the PR ran the rest, and the PR into the release branch runs the `promotion` jobs.
# - A PR into dev runs a listed job while its result on dev is not a pass (get-failed-dev-jobs.sh), so the PR shows the break and proves its fix, or when the PR changes a path its `runOnPrWhenChanged` names.
# - A PR into the release branch is the gate before a release. It runs every job, but skips the `every-merge` jobs when the run on dev already tested the same files; a job with `promotionRun` then runs its promotion tests alone.
# - Any other run (a schedule, a run by hand) runs every job.
# - With `"releaseBranch": null` no PR is the gate before a release, so the push to dev runs the `promotion` jobs and tests too.
#
#   choose-jobs.sh <workflow file>
#
# The action.yml beside this script passes the run's facts as PROJECT_DIR, EVENT, BRANCH, BASE, PR, MERGE_SHA, and HEAD_SHA.
set -euo pipefail

workflow=$1
project=${PROJECT_DIR:-.}
# GitHub can run an action from a directory outside the checkout, so the list is not found from this script's path.
export AFTER_MERGE_JOBS="$GITHUB_WORKSPACE/$project/checks/ci/after-merge-jobs.json"
release_branch=$(jq -r '.releaseBranch // ""' "$AFTER_MERGE_JOBS")
dev_tests=every-merge
[ -n "$release_branch" ] || dev_tests=all

# The listed jobs of the workflow that meet a jq condition.
listed() {
    jq -c --arg workflow "$workflow" "[.jobs[] | select(.workflow == \$workflow and ($1)) | .job]" "$AFTER_MERGE_JOBS"
}

write() {
    {
        echo "pr-jobs=$1"
        echo "after-merge-jobs=$2"
        echo "tests=$3"
    } >>"$GITHUB_OUTPUT"
}

if [ "$EVENT" = push ] && [ "$BRANCH" = dev ]; then
    if [ -n "$release_branch" ]; then
        jobs=$(listed '.category == "every-merge"')
    else
        jobs=$(listed true)
    fi
    write false "$jobs" "$dev_tests"
    exit 0
fi

if [ "$EVENT" != pull_request ]; then
    jobs=$(listed true)
    write true "$jobs" all
    exit 0
fi

if [ "$BASE" = "$release_branch" ]; then
    # The run on dev tested the head commit. Its result holds for the merge only when the merge changes no file, so the release branch has nothing that dev lacks.
    merge_tree=$(gh api "repos/{owner}/{repo}/git/commits/$MERGE_SHA" --jq .tree.sha)
    head_tree=$(gh api "repos/{owner}/{repo}/git/commits/$HEAD_SHA" --jq .tree.sha)
    # A run that still goes counts: its checks show on this PR, on the same commit.
    dev_run=$(gh run list --workflow "$workflow" --event push --commit "$HEAD_SHA" --limit 1 \
        --json status,conclusion,url \
        --jq '.[0] // empty | select(.status != "completed" or .conclusion == "success") | .url' 2>/dev/null) || true
    if [ "$merge_tree" = "$head_tree" ] && [ -n "$dev_run" ]; then
        echo "::notice::Of the after-merge jobs of $workflow, only the promotion jobs and tests run in this PR: the run on dev tested the same files, and its checks show on this PR: $dev_run"
        jobs=$(listed '.category == "promotion" or .promotionRun')
        write true "$jobs" promotion
    else
        echo "::notice::The after-merge jobs of $workflow run in this PR: no run on dev that passed or still goes tested the same files."
        jobs=$(listed true)
        write true "$jobs" all
    fi
    exit 0
fi

chosen=()
# Read into a variable first, so `set -e` stops the gate when the script fails; a failed gate skips every job, which the PR shows as red.
not_passing=$("$(dirname "$0")/get-failed-dev-jobs.sh" "$workflow")
while IFS=$'\t' read -r state _ job run_url _ _; do
    [ -n "$job" ] || continue
    case "$state" in
        failure) echo "::notice::$job runs in this PR because its last run on dev failed: $run_url" ;;
        stopped) echo "::notice::$job runs in this PR because its newest run on dev stopped with no result: $run_url" ;;
        *) echo "::notice::$job runs in this PR because dev has no finished run of it." ;;
    esac
    chosen+=("$job")
done <<<"$not_passing"

changed=$(gh api "repos/{owner}/{repo}/pulls/$PR/files?per_page=100" --paginate --jq '.[].filename')
prefix=""
[ "$project" = . ] || prefix="$project/"
patterns=$(jq -r --arg workflow "$workflow" --arg prefix "$prefix" '.jobs[] | select(.workflow == $workflow) | .job as $job | (.runOnPrWhenChanged // [])[] | [$job, $prefix + .] | @tsv' "$AFTER_MERGE_JOBS")
while IFS=$'\t' read -r job pattern; do
    while IFS= read -r file; do
        # A bash pattern, unlike an Actions `paths` filter: `*` also matches `/`, so `.github/codeql/*` covers every file below it.
        # shellcheck disable=SC2053
        if [ -n "$job" ] && [[ $file == $pattern ]]; then
            echo "::notice::$job runs in this PR because it changes $file."
            chosen+=("$job")
            break
        fi
    done <<<"$changed"
done <<<"$patterns"

# The `+` form, because bash 3.2 (macOS) calls an empty array unbound under `set -u`.
write true "$(printf '%s\n' ${chosen[@]+"${chosen[@]}"} | jq -Rsc 'split("\n") | map(select(. != "")) | unique')" "$dev_tests"
