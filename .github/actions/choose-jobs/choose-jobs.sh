#!/usr/bin/env bash
# CI's gate for a workflow that holds a job of checks/ci/after-merge-jobs.json (checks/README.md). It writes two outputs to GITHUB_OUTPUT, which every job of the workflow reads:
#
#   pr-jobs=true|false        whether the jobs the list does not name run
#   after-merge-jobs=[...]    the listed jobs that run, as a JSON array
#
# - The push to dev runs the listed `every-merge` jobs only: the PR ran the rest.
# - A PR into dev runs a listed job while its result on dev is not a pass (get-failed-dev-jobs.sh), so the PR shows the break and proves its fix, or when the PR changes a path its `runOnPrWhenChanged` names.
# - A PR into main is the gate before a release: it runs every job, but skips the `every-merge` jobs when the run on dev already tested the same files.
# - Any other run (a schedule, a run by hand, a release workflow's call on the push to main) runs every job.
#
#   choose-jobs.sh <workflow file>
#
# The action.yml beside this script passes the run's facts as EVENT, BRANCH, BASE, PR, MERGE_SHA, and HEAD_SHA.
set -euo pipefail

workflow=$1
here="$(cd "$(dirname "$0")" && pwd)"
root="$(cd "$here/../../.." && pwd)"
list=${AFTER_MERGE_JOBS:-$root/checks/ci/after-merge-jobs.json}
out=${GITHUB_OUTPUT:-/dev/stdout}

listed() {
    jq -c --arg workflow "$workflow" --arg category "${1:-}" '[.jobs[] | select(.workflow == $workflow and ($category == "" or .category == $category)) | .job]' "$list"
}

write() {
    echo "pr-jobs=$1" >>"$out"
    echo "after-merge-jobs=$2" >>"$out"
}

if [ "$EVENT" = push ] && [ "$BRANCH" = dev ]; then
    write false "$(listed every-merge)"
    exit 0
fi

if [ "$EVENT" != pull_request ]; then
    write true "$(listed)"
    exit 0
fi

if [ "$BASE" = main ]; then
    # The run on dev tested the head commit. Its result holds for the merge only when the merge changes no file, so main has nothing that dev lacks.
    merge_tree=$(gh api "repos/{owner}/{repo}/git/commits/$MERGE_SHA" --jq .tree.sha)
    head_tree=$(gh api "repos/{owner}/{repo}/git/commits/$HEAD_SHA" --jq .tree.sha)
    # A run that still goes counts: its checks show on this PR, on the same commit.
    dev_run=$(gh run list --workflow "$workflow" --event push --commit "$HEAD_SHA" --limit 1 \
        --json status,conclusion,url \
        --jq '.[0] // empty | select(.status != "completed" or .conclusion == "success") | .url' 2>/dev/null) || true
    if [ "$merge_tree" = "$head_tree" ] && [ -n "$dev_run" ]; then
        echo "::notice::The after-merge jobs of $workflow do not run in this PR: the run on dev tested the same files, and its checks show on this PR: $dev_run"
        write true "$(listed promotion)"
    else
        echo "::notice::The after-merge jobs of $workflow run in this PR: no run on dev that passed or still goes tested the same files."
        write true "$(listed)"
    fi
    exit 0
fi

chosen=()
# Read into a variable first, so `set -e` stops the gate when the script fails; a failed gate skips every job, which the PR shows as red.
not_passing=$("$here/get-failed-dev-jobs.sh" "$workflow")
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
while IFS=$'\t' read -r job pattern; do
    while IFS= read -r file; do
        # A bash pattern, unlike an Actions `paths` filter: `*` also matches `/`, so `.github/codeql/*` covers every file below it.
        # shellcheck disable=SC2053
        if [[ $file == $pattern ]]; then
            echo "::notice::$job runs in this PR because it changes $file."
            chosen+=("$job")
            break
        fi
    done <<<"$changed"
done < <(jq -r --arg workflow "$workflow" '.jobs[] | select(.workflow == $workflow and .category == "every-merge") | .job as $job | (.runOnPrWhenChanged // [])[] | [$job, .] | @tsv' "$list")

# The `+` form, because bash 3.2 (macOS) calls an empty array unbound under `set -u`.
write true "$(printf '%s\n' ${chosen[@]+"${chosen[@]}"} | jq -Rsc 'split("\n") | map(select(. != "")) | unique')"
