# CI

The workflows in [`.github/workflows/`](../../.github/workflows) run the checks in CI; the folder stays where GitHub reads it. Which job runs at which moment is the table in [`checks/README.md`](../README.md).

`test-jobs.test.mjs` fails when a project's tests have no step that runs them, when a `bun run` step names a script that does not exist, when a job has no time limit, or when the workflow of `commitlint`, `lint` or `release-blockers` has a path filter.

`workflow-shell.test.mjs` fails when a workflow lacks `defaults: run: shell: bash`, or a job sets a `defaults.run` of its own without it. GitHub's default shell has no `pipefail`, so a command that fails in front of a pipe would leave its step green. With `pipefail`, `printf … | grep -q` can fail on a long text although it matches, because `grep` stops reading at the first match: write `grep -q … <<<"$text"`.

`docs-only-paths.test.mjs` holds the one list of paths that a workflow skips when a change touches docs alone, and fails when a workflow's own copy differs. A workflow that does read one of those files goes into the test's `READ_ANYWAY`, with the reason.

Each job sets up Node.js from `.node-version` and Bun from `packageManager` through the setup action (`.github/actions/setup/action.yml`). `publish.yml` keeps its own steps, because `setup-node` sets the npm registry there. The workflows name a local action with `$/`, which needs GitHub's runner 2.336.0 or newer; GitHub's machines have it.

## A slow job runs after the merge

A PR into `dev` waits only for fast jobs. [`after-merge-jobs.json`](after-merge-jobs.json) lists the slow ones; a job that it does not name runs on each PR. The gate `choose-jobs` ([`.github/actions/choose-jobs/`](../../.github/actions/choose-jobs)), the first job of each workflow that holds a listed job, decides which jobs run:

| The run                                             | Listed jobs                                                                       | The other jobs |
| --------------------------------------------------- | --------------------------------------------------------------------------------- | -------------- |
| The push to `dev`                                   | all                                                                               | none           |
| A PR into `dev`                                     | each one that is red on `dev`, or whose `runOnPrWhenChanged` names a changed file | all            |
| A PR into `main`, its files tested by the `dev` run | none                                                                              | all            |
| Any other PR into `main`, a schedule, a run by hand | all                                                                               | all            |

The fields of the list:

- `releaseBranch`: the branch that a release PR goes into.
- `workflow` and `job`: the workflow's file name, and the job's key in it.
- `category`: `every-merge`, after each merge into `dev`. The gate also knows `promotion`, for a job that runs only on the PR into `main`, and `promotionRun`, for a job that holds such tests beside its others; no job here uses them.
- `runOnPrWhenChanged`: paths, as bash patterns in which `*` matches `/` too. A PR that changes one of them runs the job.
- `localCheck`: the command that runs the job on the Mac, if there is one.

To make a job slow, add its entry, give its workflow the `choose-jobs` job and the push to `dev` as `e2e.yml` has them, and give each job of that workflow its `if`: a listed one as in `e2e.yml`, any other one `needs.choose-jobs.outputs.pr-jobs == 'true'`, with `pr-jobs` among the outputs of `choose-jobs`. `after-merge-gate.test.mjs` fails when the list and the workflows disagree.

**A red job on `dev` is fixed before the next PR.** The Claude Code hook [`block-pr-while-dev-jobs-fail.mjs`](../../.claude/hooks/block-pr-while-dev-jobs-fail.mjs) stops a `gh pr create`, and a `git push` to a branch with an open PR, while a listed job is red on `dev`. It names the failed run, the PRs merged since, and the job's `localCheck`. The branch takes the fix as a commit of its own, and the hook lets the PR through once its body holds the failed run's URL. A newer run that still goes does not count until it passes. When GitHub cannot be read, the hook lets the command through and says so.

Two limits: a failed run that covers two merges does not say which one broke the job ([docs/limitations.md](../../docs/limitations.md)), and a push from outside Claude Code passes no hook, so there only CI shows the red job.

The daily job `report-stalled-after-merge-runs` in `maintenance.yml` reads each workflow of the list. It opens the issue **Fix: `<workflow>` on dev is not running** when a run on `dev` has waited or run for over an hour, or the newest `dev` commit that the workflow checks has had no run for an hour, and closes it when the workflow runs again.

## A decision for a person on a PR

A check that finds something only a person can decide writes one Markdown file into `$RUNNER_TEMP/needs-human/`, and the next step of its job runs `needs-human.mjs` on that folder: it labels the PR `needs-human` and comments the files' text, once per text. The `unit-test-exceptions` job of `ci.yml` does this when unit tests run less code ([`checks/tests/README.md`](../tests/README.md)). A PR from a fork gets a read-only token, so the step skips it, and the note stays in the job's log. A PR into `main` is skipped too, because each of its changes had its decision in the PR into `dev`.

## A red workflow on `dev`

A workflow that runs on `dev` with no PR behind it, on a push (`CI`, `e2e`, `CodeQL`, `dependency-submission`) or on a schedule (`CodeQL`, `dependency-submission`, `maintenance`, `renovate`), shows a red run only in GitHub's emails. The daily job `report-red-workflows` in `maintenance.yml` runs `report-red-workflows.mjs`, which reads the workflow files of the repo, so a new workflow is covered with no change. For each one with a job that has been red for over a day, it opens the issue **Fix: `<workflow>` on dev is red**, labelled `bug`, with each red job and its first red run. It closes the issue when none of these jobs is red any more.

- Each job is judged alone, because a green run may have skipped the red job: a push to `dev` runs only the listed jobs of `CI`.
- A cancelled or skipped run or job counts as neither red nor green. A run that GitHub could not start counts as red.
- A run started by hand can close the issue and never opens one, because the person who started it sees its result. A red run that passes when it is run again counts as green.
- Runs on `main` are not covered: whoever merges a release waits for its publish run.
