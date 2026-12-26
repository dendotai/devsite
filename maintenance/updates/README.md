# Updates

Every version pin in the repo gets an update job or a reason why it has none. A version pin is any place that picks a version of something from outside the repo: an exact version, a range, a major only (`@v6`), `latest`, or copied content with no version string.

## How updates run

Renovate opens the update PRs. [`.github/workflows/renovate.yml`](../../.github/workflows/renovate.yml) runs it every Monday at 03:17 UTC, and **Run workflow** on the workflow's page in the Actions tab starts a run at any time. A tick of the checkbox "If you want to rebase/retry this PR, check this box" in an update PR's description starts a run too; every other edit of the description starts a run that the job's `if` skips. It runs as a GitHub App, because a PR opened with `GITHUB_TOKEN` starts no workflow, so its checks would never run. A failed run is read at Renovate's debug level with **Re-run jobs** → **Enable debug logging** on the run's page, because the log at the default level does not name a failed lock file update or post-upgrade command.

The workflow starts Renovate through `run-renovate.mjs`, because Renovate itself ends green when it could not update a PR. The script reads Renovate's report (`reportType: file`) and ends red when a branch in it has the result `error`, or when Renovate stopped before any PR, such as on an invalid `renovate.json` (`exitCodeForErrors`). Renovate's warnings do not turn a run red, because most good runs have some.

Each update PR runs the checks of a PR into `dev` ([`checks/README.md`](../../checks/README.md)) on the new version, and the slow checks run after its merge. Nothing merges unattended.

[`renovate.json`](../../renovate.json) holds the rules:

- Every dependency stays at an exact version (`:pinAllExceptPeerDependencies`), so what runs is what the PR tested. The published package's `dependencies` and `peerDependencies` keep ranges (`rangeStrategy: auto`), because an exact version there forces every project that installs devsite to install that exact copy. `Package.swift` keeps `from:` too, because Renovate writes an exact Swift version in a form that `Package.swift` cannot hold; `Package.resolved` holds the exact ones.
- Every `uses:` keeps its full commit SHA, and Renovate updates the SHA and the `# vX.Y.Z` comment together.
- Every update, majors included, arrives in one PR a week (`group:all`), so a week's updates take one check run and one merge.
- Renovate proposes a version only once it is 5 days old (`minimumReleaseAge`), so malware scanners get time to flag a bad release and npm's 72-hour unpublish window has closed. A `[SECURITY]` update skips the wait, because Renovate's `vulnerabilityAlerts` defaults set `minimumReleaseAge` to null. Own packages (`@den-ai/**`) skip it too: they publish from their own CI through npm trusted publishing, so a stolen npm token cannot publish them.
- An update PR's description holds the table of updates, Renovate's warnings and notes, the rebase/retry checkbox, and the release notes, in that order (`prBodyTemplate`). The checkbox comes before the release notes, because Renovate cuts a description at 50,000 characters, and a cut inside a code block of the release notes leaves the box unreachable. Renovate's configuration section and footer are left out, because they say the same in every PR.
- Every update PR that bumps `@biomejs/biome` runs `bun install`, then `bunx biome check --write --linter-enabled=false .` with the new Biome, and Renovate commits each file it changes. A Biome release can format or sort the same code another way, and no code passes `lint` under both versions, so the new form has to come in the PR that bumps Biome. The Swift formatter is not run, because it comes from `tools.toml`, not from Biome. A new lint rule that reports an error or a warning still fails the PR, because its fix is a code decision: a commit by hand in that same PR ("With hand commits" below) changes the code, or mutes the line with a reason (`checks/lint/README.md`). A rule nobody wants is turned off in `biome.json`.
- The CI tools (`renovate`, `semantic-release` and its preset `conventional-changelog-conventionalcommits`) run only in workflows, so they sit in `.github/package.json` with their own `.github/bun.lock`, outside the root workspace: each job that runs one runs `bun install --frozen-lockfile --cwd .github` and the tool from `.github/node_modules/.bin`, and Renovate bumps them like any other package.
- Three regex rules read the pins Renovate has no manager for: Caddy in `apps/macos/Tests/CADDY_VERSION`, the Swift packages in `apps/macos/Package.resolved`, and each table of `tools.toml` ([`maintenance/tools/README.md`](../tools/README.md)).

## A version another package does not allow

A package can name the versions of another package it works with (`peerDependencies`), and `bun install` puts a version outside that range beside it with exit code 0 and no warning. So after Renovate made its PRs, `maintenance/updates/run-renovate.mjs` compares each listed package in a PR's `bun.lock` with the ranges the other listed packages allow, and runs Renovate again for each pair that does not fit:

- The next run allows only the versions in that range (`allowedVersions` in `RENOVATE_PACKAGE_RULES`), so the PR takes the newest version that fits. When no version fits, the package that asks for the range stays on its version of the base branch.
- `RENOVATE_CHECKED_BRANCHES` makes Renovate build the PR again. Without it, an update that drops out of Renovate's list stays in the open PR.
- One comment on the PR names each held package, its version, the version it did not take, and the package that does not allow it. Every run tries the update again and changes that comment, or deletes it when nothing is held back.
- After three more runs the job ends red, and the comment names the pair that is left.
- A PR with commits by hand and a `[SECURITY]` PR get only the comment. A new build would throw away the commits, and a security fix that does not fit is a person's decision.
- A pair that does not fit on the base branch already stays as it is, and the comment names it.

No rule names a package or a version, so a pair that starts to fit needs no edit.

## The weekly PR

The weekly PR keeps its branch (`renovate/all`), so each later run updates that branch and the same PR. A run with no update left closes the PR, adds `- autoclosed` to its title, and deletes the branch.

- **In conflict:** tick the checkbox in the PR's description. Renovate makes the PR's commit again from `dev`, and the checks run on the new commit.
- **With hand commits:** an update that needs a code change gets the fix as commits in the PR's own branch. Renovate stops updating a branch that has a commit by hand ([Renovate's docs](https://docs.renovatebot.com/updating-rebasing/)). Never tick the checkbox on such a PR, because the tick throws the hand commits away; clear a conflict there by merging `dev` into the branch by hand. When no update is left for it, Renovate adds `- abandoned` to the title and leaves the PR open; merge it or close it by hand.
- **Declining an update:** a rule in `renovate.json` skips its version (`"matchPackageNames": ["<name>"], "allowedVersions": "!/^1\\.2\\.3$/"`), then a tick of the checkbox makes the PR again without it. Delete the rule once a newer release passes. Closing the PR declines nothing: the next run opens it again.

## Intermediate packages

Every update PR runs `update-intermediate-packages.mjs`, which deletes `bun.lock` and `.github/bun.lock` and resolves each again with `bun install --ignore-scripts`, so every intermediate package (one no `package.json` lists) moves to the newest version its parents' ranges allow, and each `package.json` stays as it is. Renovate moves only the packages a `package.json` lists, so without it a security fix for an intermediate package never arrives, and its Dependabot alert stays open.

An intermediate package waits as long as `minimumReleaseAge` (bun's `--minimum-release-age`), except for a security fix: after the install the script runs `bun audit fix`, which reads the advisories from the npm registry with no token and moves each package with a hole to the lowest version without it that every parent's range allows, also a version that is younger than the wait. Everything else keeps its wait, and the log names each such fix. `bun audit fix` also moves an exact version in a `package.json`; the script puts that back, because a `[SECURITY]` update brings it. The run fails when the registry gives no list of advisories. A package that every `package.json` lists at an exact version skips bun's wait, because Renovate already applied it. A listed range keeps the wait, because bun picks its version. A package a listed parent needs in a younger version gets in too, because bun otherwise fails the install. A fix that only an intermediate package needs arrives at once with **Run workflow** on the Renovate workflow's page, without the wait for Monday. Renovate runs only the commands that `RENOVATE_ALLOWED_COMMANDS` in `renovate.yml` matches, so a new task command adds its pattern there. A rule's `postUpgradeTasks` replace an earlier rule's for its packages, so each rule with tasks of its own runs `update-intermediate-packages.mjs` first too.

## `bun.lock` is never edited by hand

Deleting a line of `bun.lock` makes Bun ignore the whole file and resolve every package again, so a change meant for one package moves all of them. Bun changes the file: `bun add --exact <name>@<version>`, `bun remove <name>`, or `bun install` after an edit of a `package.json`.

## Security advisories

A security advisory for a pinned version reaches the project as an update PR or an issue, never only as a notification or an email, because those have no owner and no reminder.

- **GitHub's Dependabot alerts:** GitHub's own parser reads `package.json` and workflows, not `bun.lock` or `Package.resolved`, and raises no alert for an action pinned to a commit SHA. So on each push to `dev`, [`.github/workflows/dependency-submission.yml`](../../.github/workflows/dependency-submission.yml) sends every pin in Renovate's report, plus every package in `bun.lock` and `.github/bun.lock`, to the dependency graph as a snapshot (`build-dependency-snapshot.mjs`). Only installed versions go in: a range in a `package.json` (a peer) goes in at the version that the nearest `bun.lock` installs for it, and a range that installs nothing is left out, because GitHub raises an alert for a range when any version in it has a hole. An action goes in at the version in its `# vX.Y.Z` comment, a Swift package at its version in `apps/macos/Package.resolved`, and Caddy as the Go module `github.com/caddyserver/caddy/v2`. An npm package goes in as `runtime` when a path from a workspace's `dependencies`, `optionalDependencies` or `peerDependencies` reaches it in `bun.lock` (an optional peer does not count), and as `development` otherwise, so an alert says whether devsite itself loads the package. A new snapshot replaces the last one, so a removed or bumped pin closes its alert. A pin kind the script has no package URL for fails the job, so no pin drops out unseen.
- **The signal:** the weekly Renovate run reads the repo's alerts and opens a `[SECURITY]` update PR (`vulnerabilityAlerts`, on by default).
- **A dependency's own advisory list:** GitHub raises an alert only for an advisory it has reviewed, so the scheduled `dependency-submission` run reads the lists in "Advisory lists read weekly", up to 7 days after an advisory is published.

### One-time repository setup for advisories

- Turn on Dependabot alerts and the dependency graph, because Renovate opens a `[SECURITY]` PR only from an alert, and GitHub refuses the snapshot while the graph is off: `bun setup/github-repo-settings.mjs` turns them on ([setup/README.md](../../setup/README.md)).

## Version pins with no update job

- `gh`, `jq`, `swift` and the other tools of a runner image: they come with the image, which `runs-on` pins.
- The `$schema` URL in `renovate.json`: an editor hint, always the newest on purpose.
- `docs/agents/` and the "Agent skills" section of `CLAUDE.md`: settings for skills installed outside the repo.

A change that adds a pin Renovate does not find on its own adds a rule to `renovate.json` in the same commit, or adds its reason here.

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

- Every regex finding against the places in `renovate-pins.json`, both ways and counted, so a file with two versions of one name has two lines in the list, and the loss of one of them shows.
- Every tracked `package.json` with dependencies, and every workflow with a `uses:` line or a versioned `runs-on:`, against the files the `bun` and `github-actions` managers found.

A pin Renovate found that the list lacks opens one PR that adds a line for each such pin (`open-pins-pr.mjs`, as the Renovate app), so the PR needs no edit before it merges; a pin an open PR already adds joins that PR. When a rule in `renovate.json` matches a line it should not, fix the rule, then close the PR.

A listed pin Renovate no longer finds, or a file a manager skipped, opens one issue, **Renovate missed an expected version pin**, labelled `needs-human`, or comments on it when it is already open, because the fix needs to know whether the change was meant. Fix the rule or the list, then close the issue.

A script that reads another tool's output (a report, a `--json` answer) fails with its own message on any other shape, and its tests include an empty and a partial answer, because the other tool can change its shape in any release.
