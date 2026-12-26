#!/usr/bin/env bash
# Prints each job of checks/ci/after-merge-jobs.json that runs on the push to `dev` and whose result there is not a pass, one tab-separated line per job. Those are the `every-merge` jobs, and with `"releaseBranch": null` the `promotion` jobs too.
#
#   <state> <workflow> <job> <run URL> <run start> <URL of a newer run that still goes>
#
# <state> is `failure` (the last finished run of the job on dev failed), `stopped` (the newest run stopped with no result), or `unknown` (no finished run, or `gh` could not read the runs). The last two columns are empty when they do not apply.
# A running run says nothing about dev, and neither does a run that a newer merge stopped, so the last run that finished decides. The newest run is the exception: no newer merge stopped it, so it hit the job's time limit or was stopped by hand, and dev has no result.
# choose-jobs.sh runs each printed job on a PR into dev; the Claude Code hook block-pr-while-dev-jobs-fail.mjs stops a PR while a job is `failure` or `stopped`.
#
#   get-failed-dev-jobs.sh [<workflow file>]
#
# `gh` reads the repo from GH_REPO, or from the git remote of the current directory. AFTER_MERGE_JOBS names the list file; without it, the list of the repo this script lies in is read.
set -euo pipefail

list=${AFTER_MERGE_JOBS:-$(dirname "$0")/../../../checks/ci/after-merge-jobs.json}
only_workflow=${1:-}
# One `<workflow> <job>` line per job, read before the loop, so `set -e` stops the script when the list cannot be read.
jobs_on_dev=$(jq -r --arg only "$only_workflow" '.releaseBranch as $release | .jobs[] | select(($release == null or .category == "every-merge") and ($only == "" or .workflow == $only)) | "\(.workflow) \(.job)"' "$list")

jobs_of_run() {
    local cache="$tmp/jobs-$1"
    if [ ! -f "$cache" ]; then
        # The jobs of the run's latest attempt; a job that a rerun passed counts as passed.
        gh api "repos/{owner}/{repo}/actions/runs/$1/jobs?per_page=100" --paginate </dev/null >"$tmp/jobs-raw" 2>/dev/null || return 1
        jq -r '.jobs[] | [.name, (.conclusion // "")] | @tsv' "$tmp/jobs-raw" >"$cache"
    fi
    cat "$cache"
}

conclusion_of() {
    awk -F'\t' -v job="$1" '$1 == job { print $2; exit }'
}

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

for workflow in $(awk '{ print $1 }' <<<"$jobs_on_dev" | sort -u); do
    jobs=$(awk -v workflow="$workflow" '$1 == workflow { print $2 }' <<<"$jobs_on_dev")
    # Newest first. A PR's run names its head branch, so `--branch dev` also matches the release PR from dev into main: those runs go.
    # The list call fails while the workflow is not on the default branch yet, in the PR that adds it.
    if ! gh run list --workflow "$workflow" --branch dev --limit 50 --json databaseId,status,conclusion,event,url,createdAt >"$tmp/runs-raw" 2>/dev/null; then
        for job in $jobs; do
            printf 'unknown\t%s\t%s\t\t\t\n' "$workflow" "$job"
        done
        continue
    fi
    jq -r '.[] | select(.event != "pull_request") | [.databaseId, .status, .url, .createdAt] | @tsv' "$tmp/runs-raw" >"$tmp/runs"

    for job in $jobs; do
        state=unknown run_url="" run_start="" running_url="" newest=true
        while IFS=$'\t' read -r id status url created; do
            if [ "$status" != completed ]; then
                [ -n "$running_url" ] || running_url=$url
                newest=false
                continue
            fi
            if ! conclusions=$(jobs_of_run "$id"); then
                break
            fi
            conclusion=$(conclusion_of "$job" <<<"$conclusions")
            # A gate that did not pass skips every job, so its own result counts. After a gate that passed, a skipped job says nothing: the list did not have it yet.
            if [ "$conclusion" = skipped ]; then
                conclusion=$(conclusion_of choose-jobs <<<"$conclusions")
                [ "$conclusion" != success ] || conclusion=""
            fi
            case "$conclusion" in
                success)
                    state=success
                    break
                    ;;
                failure | timed_out | startup_failure)
                    state=failure run_url=$url run_start=$created
                    break
                    ;;
                cancelled)
                    if $newest; then
                        state=stopped run_url=$url run_start=$created
                        break
                    fi
                    ;;
            esac
            newest=false
        done <"$tmp/runs"
        if [ "$state" != success ]; then
            printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$state" "$workflow" "$job" "$run_url" "$run_start" "$running_url"
        fi
    done
done
