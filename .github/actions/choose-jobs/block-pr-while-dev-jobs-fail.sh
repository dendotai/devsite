#!/usr/bin/env bash
# Claude Code `PreToolUse` hook (.claude/settings.json): blocks a `gh pr create`, and a `git push` to a branch with an open PR, into dev or main while a job of checks/ci/after-merge-jobs.json failed on dev or stopped there with no result (get-failed-dev-jobs.sh). The branch fixes the job first, so the job runs about once before a merge: the PR's CI runs it (choose-jobs.sh) and shows the fix.
# The PR goes through once its body holds the URL of each failed run. The hook runs no check itself: its message names the job's `localCheck`.
set -euo pipefail

input=$(cat)
command=$(jq -r '.tool_input.command // ""' <<<"$input")
cwd=$(jq -r '.cwd // ""' <<<"$input")
root=$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null) || exit 0
here="$root/.github/actions/choose-jobs"
# A branch cut before the gate existed has nothing to run.
if [ ! -x "$here/get-failed-dev-jobs.sh" ]; then
    exit 0
fi

pass_with_notice() {
    jq -nc --arg message "$1" '{systemMessage: $message}'
    exit 0
}

# A match in other text (an `echo`) only costs the read of the runs. Also matches `gh -R <repo> pr create` and `git -C <dir> push`.
if grep -qE '(^|[^[:alnum:]_-])gh( .*)? pr +create' <<<"$command"; then
    base=$(grep -oE '(--base|-B)[ =]+[^ ]+' <<<"$command" | tail -n 1 | sed -E 's/^(--base|-B)[ =]+//; s/["'\'']//g') || true
    base=${base:-dev}
    body=$command
    body_file=$(grep -oE '(--body-file|-F)[ =]+[^ ]+' <<<"$command" | tail -n 1 | sed -E 's/^(--body-file|-F)[ =]+//; s/["'\'']//g') || true
    if [ -n "$body_file" ]; then
        case "$body_file" in
            /*) ;;
            *) body_file="${cwd:-.}/$body_file" ;;
        esac
        body+=$'\n'$(cat "$body_file" 2>/dev/null || true)
    fi
    action="open the PR"
elif grep -qE '(^|[^[:alnum:]_-])git( .*)? push( |$)' <<<"$command"; then
    branch=$(git -C "$root" branch --show-current)
    [ -n "$branch" ] || exit 0
    pr=$(cd "$root" && gh pr view "$branch" --json state,baseRefName,body 2>/dev/null) || exit 0
    [ "$(jq -r .state <<<"$pr")" = OPEN ] || exit 0
    base=$(jq -r .baseRefName <<<"$pr")
    body=$(jq -r .body <<<"$pr")
    action="push to the PR"
else
    exit 0
fi

case "$base" in
    dev | main) ;;
    *) exit 0 ;;
esac

if ! jobs=$(cd "$root" && "$here/get-failed-dev-jobs.sh" 2>&1); then
    pass_with_notice "block-pr-while-dev-jobs-fail.sh could not read the after-merge jobs on dev, so it let the PR through: $jobs"
fi

message="" unknown=""
while IFS=$'\t' read -r state workflow job run_url run_start running_url; do
    case "$state" in
        failure | stopped) ;;
        unknown)
            unknown+=" $workflow / $job;"
            continue
            ;;
        *) continue ;;
    esac
    # The URL ends at a character that is not a digit, so run 123 is not found inside run 1234.
    if grep -qE "${run_url//./\\.}([^0-9]|\$)" <<<"$body"; then
        continue
    fi
    if [ "$state" = failure ]; then
        message+=$'\n'"- $workflow / $job failed on dev: $run_url"
    else
        message+=$'\n'"- $workflow / $job stopped on dev with no result: $run_url"
    fi
    if [ -n "$running_url" ]; then
        message+=$'\n'"  A newer run still goes, and counts only once it passes: $running_url"
    fi
    merged=$(cd "$root" && gh pr list --base dev --state merged --search "merged:>=$run_start" --json url,title --jq '.[] | "    \(.url) \(.title)"' 2>/dev/null) || true
    if [ -n "$merged" ]; then
        message+=$'\n'"  PRs merged into dev since that run started:"$'\n'"$merged"
    fi
    local_check=$(jq -r --arg workflow "$workflow" --arg job "$job" '.jobs[] | select(.workflow == $workflow and .job == $job) | .localCheck // empty' "$root/checks/ci/after-merge-jobs.json")
    if [ -n "$local_check" ]; then
        message+=$'\n'"  On the Mac, \`$local_check\` runs the same check."
    else
        message+=$'\n'"  The job has no check on the Mac; the PR's CI runs it."
    fi
done <<<"$jobs"

if [ -n "$message" ]; then
    {
        echo "An after-merge job is red on dev, so fix it on this branch before you $action:$message"
        echo "Put the fix in a commit of its own, with the prefix its change takes (\`fix:\`, \`test:\`, \`ci:\`). Then put each run URL above into the PR body, with the link of the merged PR that fixed it if one did; the hook then lets the PR through."
    } >&2
    exit 2
fi
if [ -n "$unknown" ]; then
    pass_with_notice "block-pr-while-dev-jobs-fail.sh found no result on dev (no finished run, or \`gh\` could not read the runs) for:${unknown%;}. The PR's CI runs those jobs."
fi
