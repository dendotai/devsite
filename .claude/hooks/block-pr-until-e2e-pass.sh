#!/bin/bash
# Claude Code `PreToolUse` hook (.claude/settings.json): blocks a `gh pr create` whose branch changes a file other than Markdown until `bun run e2e` passes on the Mac. CI on a PR into `dev` runs e2e only while the last run on `dev` failed (checks/README.md), so without the hook a fault shows after the merge. It runs only for Claude, because a git hook would stop every push for the minute the tests take.
set -euo pipefail

input=$(cat)
command=$(jq -r '.tool_input.command // ""' <<<"$input")
# Also matches `gh -R <repo> pr create`; a match in other text (an `echo`) only costs one run.
if ! grep -qE '(^|[^[:alnum:]_-])gh( .*)? pr +create' <<<"$command"; then
    exit 0
fi

cwd=$(jq -r '.cwd // ""' <<<"$input")
root=$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null) || exit 0
# A branch cut before the root `e2e` script existed has nothing to run.
if ! jq -e '.scripts.e2e' "$root/package.json" >/dev/null 2>&1; then
    exit 0
fi
if ! changed=$(git -C "$root" diff --name-only origin/dev...HEAD -- ':(exclude,glob)**/*.md' 2>&1); then
    echo "git diff origin/dev...HEAD failed, so the e2e check cannot tell what the branch changes (run \`git fetch origin dev\`): $changed" >&2
    exit 2
fi
if [ -z "$changed" ]; then
    exit 0
fi

if ! report=$(bun run --cwd "$root" e2e 2>&1); then
    {
        echo "\`bun run e2e\` failed; fix each failed test, commit, and open the PR again:"
        echo "$report"
    } >&2
    exit 2
fi
