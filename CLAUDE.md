# devsite

## Branches

Feature branches merge into `dev` via PR. `main` follows `dev`; keep them close.

## Layout

A bun workspace in Stack's layout. `packages/devsite` is the npm package `@den-ai/devsite` (`src/`, `tests/`, `assets/`, and the `package.json` with the publish fields). `apps/macos` holds devsite.app's sources and has no `package.json`: the app's scripts, and the SwiftPM package of the Swift devsite node (ADR 0006); `build:app` builds the app into `dist/devsite.app`. The root `typecheck`, `test`, `lint`, and `format` run that task in every project under `apps/` and `packages/` through `scripts/run-in-every-app.mjs`: a project with a `package.json` runs its script, and `apps/macos` runs its executable `scripts/<task>` (SwiftLint, SwiftFormat, Swift Testing; `maintenance/code-style/README.md`). A project name after the task runs one project (`bun run lint devsite`; for the tests, `bun run test:apps devsite`), as the Linux job `lint` in `lint.yml` does, because the Swift tools need macOS. Around that, `typecheck` checks the root `tests/` TypeScript (`tsconfig.json`, on the shared `tsconfig.base.json`), `test` runs `test:apps` (that run in every project, one after another) and `test:root` (the tests in the root `checks/`, `maintenance/`, `scripts/`, `setup/` and `tests/`) at the same time, and `lint` and `format` run Biome and the check for wrapped comments over the whole repo first, and `lint` also checks the workflow files with zizmor (`checks/lint/README.md`). `build` runs each workspace's script with `bun --filter '*'`. The root `e2e` runs the npm package's tests that start a devsite node, which `test` leaves out (`checks/README.md`); they start the Swift devsite node that `apps/macos/scripts/e2e` builds, and `DEVSITE_TEST_NODE` names another devsite node binary.

The folders `checks/` (git hooks, lint, CI, unit tests), `maintenance/` (updates, tools, Swift code style) and `setup/` (GitHub repo settings) each hold their scripts, tests, data and README together. A new one adds itself to `FOLDERS` in the root `vitest.config.ts`, or its tests never run. A file often fits more than one place. One that exists stays where it is, because a move breaks each path that names it, and a move is proposed to the maintainer with what it gains.

## Code layout

devsite.app's Swift code is one SwiftPM target per module, in `apps/macos/Sources/<module>`. Each fact, each managed thing, and each rule has one module that owns it, and a module imports only what this map allows:

| Module               | Holds                                                                                                                                                       | May import                                                                                                                                                         |
| -------------------- | ----------------------------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `DevsiteMachine`     | Facts of this machine: paths, settings, programs, Homebrew, firewall, Tailscale's CLI and status, Keychain, clock, Caddy's admin API and its CA root answer | nothing                                                                                                                                                            |
| `DevsiteNodeApi`     | The node's answers, ports, headers, protocol number, tailnet refresh, name rule, bodies, version                                                            | nothing                                                                                                                                                            |
| `DevsiteSteps`       | A check, a step, the one `sudo` call, firewall steps, questions, diffs, a command's run, HTTP calls                                                         | `DevsiteMachine`                                                                                                                                                   |
| `DevsiteCaddy`       | Caddy's install, config, process, and CA root trust                                                                                                         | `DevsiteSteps`, `DevsiteMachine`, `DevsiteNodeApi`                                                                                                                 |
| `DevsiteDaemons`     | The two root LaunchDaemons: dnsmasq and the Caddy firewall watcher                                                                                          | `DevsiteSteps`, `DevsiteMachine`                                                                                                                                   |
| `DevsiteSetup`       | `doctor`, `setup`, `uninstall`, the node's registration, the Tailscale secret                                                                               | `DevsiteCaddy`, `DevsiteDaemons`, `DevsiteSteps`, `DevsiteMachine`, `DevsiteNodeApi`                                                                               |
| `DevsiteForwarding`  | A request sent to a dev server or to another machine                                                                                                        | `DevsiteMachine`, `DevsiteNodeApi`                                                                                                                                 |
| `DevsiteProjects`    | This machine's projects, their file, and their dev servers' processes                                                                                       | `DevsiteForwarding`, `DevsiteMachine`, `DevsiteNodeApi`                                                                                                            |
| `DevsitePeers`       | The tailnet as Tailscale lists it, calls to the nodes on other machines, their ports, and listeners                                                         | `DevsiteForwarding`, `DevsiteMachine`, `DevsiteNodeApi`                                                                                                            |
| `DevsiteMainMachine` | Heartbeats, the takeover, and the split DNS route                                                                                                           | `DevsitePeers`, `DevsiteMachine`, `DevsiteNodeApi`                                                                                                                 |
| `DevsiteNode`        | Starts the parts, serves the API and the offline page, and runs the repair after a Homebrew upgrade                                                         | `DevsiteMachine`, `DevsiteNodeApi`, `DevsiteForwarding`, `DevsiteProjects`, `DevsitePeers`, `DevsiteMainMachine`, `DevsiteCaddy`, `DevsiteDaemons`, `DevsiteSteps` |
| `DevsiteUpdater`     | Sparkle, for the node of a published build                                                                                                                  | `DevsiteMachine`, `DevsiteNode`                                                                                                                                    |
| `devsite`            | The program: its commands and the start of the node                                                                                                         | `DevsiteMachine`, `DevsiteNode`, `DevsiteNodeApi`, `DevsiteSetup`, `DevsiteUpdater`                                                                                |

- `DevsiteNode` and `DevsiteSetup` share no code of their own: what both need goes into a module both may import.
- A Swift subject of several files is its own target, and what other targets use of it is `package`, never `public`.
- The tests in `apps/macos/Tests/ModuleMapTests` fail `bun run test` when `Package.swift` or an `import` line differs from this table.

The TypeScript and JavaScript code follows these rules, so building and reviewing it judge the grouping the same way ([ADR 0011](docs/adr/0011-code-layout-and-file-names.md)):

- A module that fits in one file stays a file; what it does not export is its inside.
- A module that spans several files is a directory whose `index.ts` is its interface. Outside the directory, a file imports only the directory, never a file inside it.
- A directory with no `index.ts` only groups files, and its files are imported one by one, as in `packages/devsite/src/commands/`.
- An import cycle is fixed at its misplaced edge, in this order: a function that sits in the wrong module moves to the module whose job it does; otherwise the caller that imports both passes it into the lower-level module; otherwise the module splits along its two concerns.
- A test outside a module imports only its `index.ts`; a test of an inner part lives in the module's directory. A test that a test at the interface already covers is deleted.
- An export added to an `index.ts` only so a test can reach it is a fault: the test moves into the directory.

Lint fails on an import cycle, and on an import past the `index.ts` of a directory that `biome.json` names. A new directory with an `index.ts` gets its name there in the same change (`checks/lint/README.md`, "Imports").

## File names

A TypeScript, JavaScript, HTML or SVG file is kebab-case, `run-in-every-app.mjs`, and lint fails on another form (ADR 0011). Lint does not see the name of a directory. A rename that changes only capitals is a `git mv`, because a Mac does not see it as a change.

## Releases

The full process lives in `RELEASING.md`. Agent essentials: commit prefixes decide the published version (`fix:` and `perf:` → patch, `feat:` → minor, `BREAKING CHANGE:` footer or `!` → major; other prefixes, `docs:` included, release nothing). A release PR (`dev` → `main`) is titled `Release TBD` with a `## What's Changed` commit list; the publish run retitles it to the released version. Before a release PR is marked ready, the docs are read against it (`RELEASING.md` lists them). Merge release PRs with a merge commit, never squash. `packages/devsite/package.json` stays at `0.0.0` — never bump it by hand and never push a `v*` tag by hand.

## Commits

Every commit message and the title of each PR into `dev` takes a conventional prefix (`feat:`, `fix:`, `chore:`, …), because the prefixes set the release version when `dev` merges into `main`.

## Git hooks

In a fresh clone, run `bun install` before the first commit, because the `prepare` script turns the hooks on at install, and a commit before it is checked only in CI.

Never pass `--no-verify`: fix what the hook reports. A hook runs only a check that takes seconds; the build and the e2e tests stay in CI. A new fast check goes into the `githook:*` script of the hook it fits in `package.json`. How the hook files are built and turned on, and the Claude Code hook that checks a PR title, are in `checks/githooks/README.md`. Which check runs at which moment is the table in `checks/README.md`.

## Gaps

A gap a change would leave is a question to the maintainer: fix it now, open an issue, or accept it. For a gap only a rare case reaches (no ordinary use of devsite leads to it), the question recommends accept, because a fix adds code to maintain for a case almost no one reaches. Only an accepted one goes into `docs/limitations.md`, with the reason why it is accepted.

## Tests

Unit tests run 100% of the JavaScript and TypeScript: every line, function and branch (ADR 0010). `bun run test` fails on a line no test runs, and `checks/tests/README.md` says what to do then. A test states a behaviour someone relies on, because a test that only runs the code hides that nothing checks it.

A test run uses parallelism: first where it costs nothing (a flag, a config option), then through costlier changes, such as tests that own their state, so any runner can split them.

Before a PR into `dev`, run the e2e tests that fit the change, by file, because CI runs them only after the merge and no hook runs them: `apps/macos/scripts/e2e` builds the Swift devsite node they start, then `bun run e2e tests/vite.test.ts` or `bun run e2e tests/node-api.test.ts` in `packages/devsite`. `bun run e2e` at the root does both for every e2e test. A change that no e2e test reaches (docs, a unit test) runs none.

## Version pins

A change that adds a version pin, or moves, renames or reshapes a line a `customManagers` rule in `renovate.json` reads, updates `renovate.json` and `maintenance/updates/renovate-pins.json` in the same commit, because Renovate skips a version pin it cannot find and reports no error. `maintenance/updates/check-renovate.test.mjs` fails when the two disagree, and on a push to `dev` the `dependency-submission` workflow opens a PR for a pin the list lacks, and a `needs-human` issue for a listed pin Renovate missed. What counts as a version pin, and the ones with no update job, are in `maintenance/updates/README.md`.

## Commands

A program a `package.json` script runs (`biome`, `commitlint`) is a devDependency, never a global install, because a global one runs whatever version the machine has.

A script stays only where no agent is there to run its step: a CI job, a scheduled workflow (Renovate's `postUpgradeTasks` included), a git hook, a Claude Code hook, or a `package.json` lifecycle script (`prepare`) starts it. A step an agent runs in a chat is a line in the nearest README, run with commands that already exist, because a script costs upkeep, breaks on a case it never foresaw, and leads a later chat to follow the script and forget the step's goal. A script only an agent runs stays when the maintainer said yes to a failure the README line cannot prevent, and its README line says `Script, because <failure>` or names the ADR that does.

## Comments

A comment earns its place by adding something the code can't say itself: a reason, a non-obvious constraint, a deliberate divergence. A comment that restates the code, or names what a type or identifier already makes clear, is deleted.

## Times as text

A moment written as text (a log line, CLI output, a file) carries its zone or is UTC with a `Z`, because a time alone fits every zone. A page shows the viewer's local time. The Biome plugin `checks/lint/time-without-zone.grit` flags the JavaScript calls that write a time with no zone.

## Line breaks

In a file in this repo, write each paragraph, list item, and comment point on one line, whoever writes it, Claude included; the editor soft-wraps, and no tool in this repo wraps text. Line breaks go between paragraphs, list items, table rows, code blocks, separate comment points, and directive lines (`biome-ignore`, `@ts-expect-error`, JSDoc `@` tags). For comments in TypeScript and JavaScript, lint fails on a wrapped point and `bun run format` joins it (`checks/lint/README.md`, "Wrapped comments").

## Agent skills

### Issue tracker

Issues live in this repo's GitHub Issues (via the `gh` CLI). See `docs/agents/issue-tracker.md`.

### Triage labels

Default five-role vocabulary, plus `tracking`, `in-progress`, `blocks-release`, and priority labels `p0`–`p3`. See `docs/agents/triage-labels.md`.

### Domain docs

Single-context: one `GLOSSARY.md` + `docs/adr/` at the repo root. See `docs/agents/domain.md`.
