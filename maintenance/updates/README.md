# Updates

Renovate opens the update PRs: [`.github/workflows/renovate.yml`](../../.github/workflows/renovate.yml) runs it every Monday at 03:17 UTC, with the rules in [`renovate.json`](../../renovate.json). The CI tools (`renovate`, `semantic-release` and its preset `conventional-changelog-conventionalcommits`) run only in workflows, so they sit in `.github/package.json` with their own `.github/bun.lock`, outside the root workspace: each job that runs one runs `bun install --frozen-lockfile --cwd .github` and the tool from `.github/node_modules/.bin`, and Renovate bumps them like any other package.

Renovate proposes a version only once it is 5 days old (`minimumReleaseAge`), so malware scanners get time to flag a bad release and npm's 72-hour unpublish window has closed. A `[SECURITY]` update skips the wait, because Renovate's `vulnerabilityAlerts` defaults set `minimumReleaseAge` to null.

## Intermediate packages

Every update PR runs `update-intermediate-packages.mjs`, which deletes `bun.lock` and `.github/bun.lock` and resolves each again with `bun install --ignore-scripts`, so every intermediate package (one no `package.json` lists) moves to the newest version its parents' ranges allow, and each `package.json` stays as it is. Renovate moves only the packages a `package.json` lists, so without it a security fix for an intermediate package never arrives, and its Dependabot alert stays open.

An intermediate package waits as long as `minimumReleaseAge` (bun's `--minimum-release-age`). A listed package skips bun's wait, because Renovate already applied it, and a package a listed parent needs in a younger version gets in too, because bun otherwise fails the install. A fix that only an intermediate package needs arrives at once with **Run workflow** on the Renovate workflow's page, without the wait for Monday. Renovate runs only the commands that `RENOVATE_ALLOWED_COMMANDS` in `renovate.yml` matches, so a new task command adds its pattern there.

## Security advisories

A security advisory for a pinned version reaches the project as an update PR or an issue, never only as a notification or an email, because those have no owner and no reminder.

- **GitHub's Dependabot alerts:** GitHub's own parser reads `package.json` and workflows, not `bun.lock` or `Package.resolved`, and raises no alert for an action pinned to a commit SHA. So on each push to `dev`, [`.github/workflows/dependency-submission.yml`](../../.github/workflows/dependency-submission.yml) sends every pin in Renovate's report, plus every package in `bun.lock` and `.github/bun.lock`, to the dependency graph as a snapshot (`build-dependency-snapshot.mjs`). An action goes in at the version in its `# vX.Y.Z` comment, a Swift package at its version in `apps/macos/Package.resolved`, and Caddy as the Go module `github.com/caddyserver/caddy/v2`. A new snapshot replaces the last one, so a removed or bumped pin closes its alert. A pin kind the script has no package URL for fails the job, so no pin drops out unseen.
- **The signal:** the weekly Renovate run reads the repo's alerts and opens a `[SECURITY]` update PR (`vulnerabilityAlerts`, on by default).
- **A dependency's own advisory list:** GitHub raises an alert only for an advisory it has reviewed, so the scheduled `dependency-submission` run reads the lists in "Advisory lists read weekly", up to 7 days after an advisory is published.

### One-time repository setup for advisories

- Turn on the dependency graph and Dependabot alerts, because the submission API refuses a snapshot while they are off, private repositories included.
- Create the labels the advisory issues take, when the repository lacks them: `gh label create p0 --description "Critical"`, `gh label create p1 --description "High"`, and `gh label create bug`.

## Version pins with no advisory source

These pins are left out of the snapshot, because GitHub keeps no advisories for them:

- **Runner images (`ubuntu-26.04`, `macos-26`) and the tools on them:** no advisory database lists a runner image.
- **Node (`.node-version`, `node-version` in the workflows):** Node publishes its security releases on nodejs.org, in no GitHub ecosystem.
- **A pin with no version of its own:** `node-version-file` goes in where its version is.
- **A requirement in `apps/macos/Package.swift` (`from: "2.106.0"`):** not the version in use; `Package.resolved` holds that one.

## Advisory lists read weekly

Each Monday, and on a run started with **Run workflow**, `dependency-submission` reads each list in `advisory-lists.json` (`check-advisory-lists.mjs`), takes each pinned version from Renovate's report, and opens one `bug` issue per advisory whose version range covers the pinned version, `p0` when critical and `p1` otherwise. It opens no second issue for an advisory that has one in any state, so a closed issue is the decision on that advisory. An entry names the dependency as Renovate's report does (`depName`) and the repository that publishes its advisories (`repo`, the same as `depName` when left out).

- **Bun (`packageManager` in `package.json`):** read from `repos/oven-sh/bun/security-advisories`. Bun publishes its advisories in its own repository, and GitHub's reviewed database holds none of them.

## The check on each push

Renovate skips a line its regex rule cannot match, and a file its ignore presets cover, and reports no error. So on each push to `dev`, `dependency-submission` runs Renovate in extract-only mode on the checkout, and `check-renovate.mjs` compares its report with the repo:

- Every regex finding against the places in `renovate-pins.json`, both ways.
- Every tracked `package.json` with dependencies, and every workflow with a `uses:` line or a versioned `runs-on:`, against the files the `bun` and `github-actions` managers found.

A pin Renovate found that the list lacks opens one PR that adds a line for each such pin (`open-pins-pr.mjs`, as the Renovate app), so the PR needs no edit before it merges; a pin an open PR already adds joins that PR. When a rule in `renovate.json` matches a line it should not, fix the rule, then close the PR.

A listed pin Renovate no longer finds, or a file a manager skipped, opens one issue, **Renovate missed an expected version pin**, labelled `needs-human`, or comments on it when it is already open, because the fix needs to know whether the change was meant. Fix the rule or the list, then close the issue.
