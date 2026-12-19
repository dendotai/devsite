#!/bin/sh
# The gate of publish.yml: a release publishes only the files whose checks all passed. main takes only release PRs, merged with a merge commit, so the commit pushed to main has the release PR's head (dev's head) as its second parent. Every check of those files ran on that head commit, the PR's runs and the runs after its merge into dev (checks/ci/after-merge-jobs.json), so nothing runs here a second time.
# Usage: wait-for-release-checks.sh <repo> <merge commit>. Needs GH_TOKEN and a checkout with both parents.
set -eu
repo=$1
merge=$2
head=$(git rev-parse "$merge^2" 2>/dev/null) || {
    echo "$merge has no second parent: main takes only merged release PRs, so this push did not come from one"
    exit 1
}
if [ "$(git rev-parse "$merge^{tree}")" != "$(git rev-parse "$head^{tree}")" ]; then
    echo "The merge into main changes files that the release PR's head $head does not have, so no check ran on them"
    exit 1
fi
# A check of dev's head runs at most 45 minutes (codeql-swift, the longest timeout-minutes of ci.yml, e2e.yml and codeql.yml), so 50 minutes covers a merge made right after the last push to dev.
deadline=$(($(date +%s) + 3000))
while :; do
    runs=$(gh api --paginate "repos/$repo/commits/$head/check-runs?per_page=100" --jq '.check_runs[] | {name, status, conclusion}' | jq -s .)
    if [ "$(echo "$runs" | jq length)" -eq 0 ]; then
        echo "No check ran on the release PR's head $head"
        exit 1
    fi
    failed=$(echo "$runs" | jq -r '.[] | select(.status == "completed" and (.conclusion | IN("success", "skipped", "neutral") | not)) | "\(.name): \(.conclusion)"')
    if [ -n "$failed" ]; then
        echo "These checks of the release PR's head $head did not pass:"
        echo "$failed"
        exit 1
    fi
    running=$(echo "$runs" | jq -r '.[] | select(.status != "completed") | .name')
    if [ -z "$running" ]; then
        echo "Every check of the release PR's head $head passed: $(echo "$runs" | jq length) check runs"
        exit 0
    fi
    if [ "$(date +%s)" -ge "$deadline" ]; then
        echo "These checks of $head still ran after 50 minutes:"
        echo "$running"
        exit 1
    fi
    echo "Waiting for: $(echo "$running" | tr '\n' ' ')"
    sleep 30
done
