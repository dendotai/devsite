# Git hooks

The fast checks run before a commit or a push leaves the machine: `commit-msg` runs `commitlint`, `pre-commit` runs `lint`, and `pre-push` runs `typecheck` and `test`.

[`.githooks/`](../../.githooks) holds one file per git hook, named as git names it; the folder stays at the root, where `core.hooksPath` points git. The root `prepare` script runs [`install.mjs`](install.mjs) on every `bun install`, and the file sets that path. It does nothing in CI (`CI` set to anything but `false`), because CI runs each check as its own job and a release push there would run `pre-push`. It does nothing in a directory with no `.git` of its own either: `git config` would fail the install there, or set the hooks of an outer repo that holds this one as a copy.

Each hook file is a fixed header and one call of the root script named after it (`githook:pre-commit` for `.githooks/pre-commit`), so what a hook runs is set in [`package.json`](../../package.json). `githooks.test.mjs` fails when a file lacks the header, cannot run, or has no script.

A hook runs only a check that takes seconds, because it stops every commit or push for that long; the build and the e2e tests stay in CI. A new fast check goes into the `githook:*` script of the hook it fits; a check at another moment gets a new file with the same header and a new `githook:*` script.

A PR title passes through no git hook, so the Claude Code hook [`.claude/hooks/block-pr-until-title-passes-commitlint.mjs`](../../.claude/hooks/block-pr-until-title-passes-commitlint.mjs) lints it: it stops a `gh pr create` or `gh pr edit` whose title fails `commitlint`, before GitHub gets it. It counts the PR's number as four digits, so a title has at most 92 characters. It does not check a title that the shell builds (`"$TITLE"`), `--fill`, a release PR's title, or a PR in another owner's repo; the `commits` workflow does that for a PR into `dev` of this repo. `block-pr-until-title-passes-commitlint.test.mjs` holds the commands it stops and the ones it leaves alone. It reads the command through [`shell-commands.mjs`](../../.claude/hooks/shell-commands.mjs), which the hook on red after-merge jobs shares ([`checks/ci/README.md`](../ci/README.md#a-slow-job-runs-after-the-merge)).

Never pass `--no-verify`: fix what the hook reports. A fresh clone has no hook until its first `bun install`, and a branch cut before a hook file was merged has no such file. `pre-commit` and `pre-push` check the files on disk, not the staged or pushed content; CI checks the commits.
