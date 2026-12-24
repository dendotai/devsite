# CI

The workflows in [`.github/workflows/`](../../.github/workflows) run the checks in CI; the folder stays where GitHub reads it. Which job runs at which moment is the table in [`checks/README.md`](../README.md).

`after-merge-jobs.json` lists the slow jobs, which run after the merge into `dev`; `.github/actions/choose-jobs` reads it. Two daily jobs of `maintenance.yml` read it too, and each opens one issue per workflow and closes it when the fault is gone:

- **Fix: `<workflow>` on dev is red**: its runs on `dev` have been red for over a day.
- **Fix: `<workflow>` on dev is not running**: a run has waited or run for over an hour, or the newest `dev` commit it checks has had no run for an hour.

`test-jobs.test.mjs` fails when a project's tests have no step that runs them, when a `bun run` step names a script that does not exist, or when a job has no time limit.

A check that finds something only a person can decide writes one Markdown file into `$RUNNER_TEMP/needs-human/`, and the next step of its job runs `needs-human.mjs` on that folder: it labels the PR `needs-human` and comments the files' text, once per text. The `unit-test-exceptions` job of `ci.yml` does this when unit tests run less code ([`checks/tests/README.md`](../tests/README.md)). A PR from a fork gets a read-only token, so the step skips it, and the note stays in the job's log.

Each job sets up Node.js from `.node-version` and Bun from `packageManager` through the setup action (`.github/actions/setup/action.yml`). `publish.yml` keeps its own steps, because `setup-node` sets the npm registry there.
