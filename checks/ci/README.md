# CI

The workflows in [`.github/workflows/`](../../.github/workflows) run the checks in CI; the folder stays where GitHub reads it. Which job runs at which moment is the table in [`checks/README.md`](../README.md).

`after-merge-jobs.json` lists the slow jobs, which run after the merge into `dev`; `.github/actions/choose-jobs` reads it. Two daily jobs of `maintenance.yml` read it too, and each opens one issue per workflow and closes it when the fault is gone:

- **Fix: `<workflow>` on dev is red**: its runs on `dev` have been red for over a day.
- **Fix: `<workflow>` on dev is not running**: a run has waited or run for over an hour, or the newest `dev` commit it checks has had no run for an hour.

`test-jobs.test.mjs` fails when a project's tests have no step that runs them, when a `bun run` step names a script that does not exist, or when a job has no time limit.

Each job sets up Node.js from `.node-version` and Bun from `packageManager` through the setup action (`.github/actions/setup/action.yml`). `publish.yml` keeps its own steps, because `setup-node` sets the npm registry there.
