# Releasing

@den-ai/devsite is published to npm by CI. No release step runs on a laptop, and no version number is ever written by hand.

## How a release happens

1. Feature PRs merge into `dev`. Releasable work accumulates there — nothing is published until a promotion.
2. Release only when `dev` holds a change users get, and no open issue has the label `blocks-release` ([docs/agents/triage-labels.md](docs/agents/triage-labels.md#the-label-blocks-release)): the `release-blockers` check of the release PR is red while one is open. With only `docs:` or `chore:` commits, the merge releases nothing, so it waits for a `feat:`, a `fix:` or a `perf:`.
3. Open a **draft** PR from `dev` into `main`:
   - title: `Release TBD` — the version does not exist yet, it is computed during the publish run;
   - body: `## What's Changed` with the commits since the last release tag (short hash + subject + PR reference; merge commits excluded).
4. Read the docs against it: `README.md`, `description` in `packages/devsite/package.json`, and every file in `docs/` except `docs/adr/`. Check them against the commits in `## What's Changed` and against the version the PR's `semantic-release-dry-run` job logs (`The next release version is 2.1.0`). Push each fix to `dev`, where it joins the PR, then mark it ready. The README on npm changes only with a publish, and npm shows a Mermaid block as its source text, so the README holds none.
5. Merge that PR **with a merge commit — never squash**. The commit prefixes are the version input; a squash would replace them with the PR title and release nothing.
6. The push to `main` runs `.github/workflows/publish.yml`:
   - the gate `checks` (`scripts/wait-for-release-checks.sh`) runs no check again: it reads every check run on the release PR's head commit, the runs after its merge into `dev` included, waits up to 50 minutes for one that still runs, and stops the release on any that did not pass. A cancelled check of `maintenance.yml` or `renovate.yml` does not count, because a newer run stopped it, and of several `release-blockers` checks the newest one counts;
   - the `version` job runs semantic-release, at the version in `.github/package.json`, as a dry run: it computes the version from the commits since the last tag, by the table below, and publishes nothing; with no releasable commit, every later job skips;
   - the `app` job, on a macOS runner in the `prod` environment, builds `devsite.app` at that version with the node's updater on (`apps/macos/build.sh --published-release`, ADR 0008), signs it with the Developer ID certificate, starts the node from it and asks `GET /status`, notarizes and staples it, packs it into `devsite-macos-arm64.tar.gz`, and signs `appcast.xml` with devsite's EdDSA key (`SPARKLE_EDDSA_PRIVATE_KEY`). It runs before anything is published, so a failure here releases nothing;
   - the `publish` job runs semantic-release: npm publish via trusted publishing (OIDC — no tokens exist anywhere), with provenance; semantic-release publishes `packages/devsite` (its `pkgRoot`), and that package's `prepack` copies the root `README.md` and `LICENSE` into it and builds `dist/cli.js`, so the published bin runs under plain Node; the `vX.Y.Z` tag is pushed, the GitHub release notes are written, and a tag other than the one the app was built at fails the job;
   - the merged PR is retitled to `Release vX.Y.Z`;
   - the `upload` job attaches the `.tar.gz` to the release and uploads the `.tar.gz` and `appcast.xml` to `https://releases.den.ai/devsite/` with `scripts/upload-app-release.ts` (`R2_RELEASES_API_TOKEN`, `CLOUDFLARE_ACCOUNT_ID`), where installed apps and `bunx devsite init` find it.

## Invariants

- npm trusts only `publish.yml` of this repo to publish the package. The trust is set once, just before a release, with npm 11.15 or later: `npm trust github @den-ai/devsite --file publish.yml --repository dendotai/devsite --allow-publish -y`. A package owner approves it with a second factor on npm's page. [A new trust expires](https://docs.npmjs.com/trusted-publishers) when no publish through it succeeds within 2 days.
- `packages/devsite/package.json` stays at `0.0.0` on purpose. The real version lives in git tags and on npm. Never bump it by hand.
- Never push a `v*` tag by hand.
- commitlint checks every commit and the title of every PR into `dev`, so the version math never meets a malformed commit message. A squash merge of a PR with two or more commits writes the PR title as the commit subject.
- semantic-release runs at one exact version, the one in `.github/package.json` with its own `.github/bun.lock`, in `publish.yml` and in the `semantic-release-dry-run` job of `ci.yml`, on the Node that `.node-version` names. `engines.node` is the promise to users, and the `check` job's plain-Node run proves it. That job dry-runs it on every PR, so a version that cannot load the release config fails its own PR.
- Renovate's weekly PR bumps `semantic-release` and `conventional-changelog-conventionalcommits`, the release config's preset, together in `.github/package.json`, because the preset must match the changelog writer semantic-release ships.
- A promotion with nothing releasable (only `docs:`, `chore:`, `ci:`, `test:` or `refactor:` commits) is harmless: the workflow exits without publishing, and the PR keeps its `Release TBD` title.

## Which prefix raises which part

| Commits since the last tag                                       | Release             |
| ---------------------------------------------------------------- | ------------------- |
| a `fix:` or a `perf:`                                            | `v2.0.0` → `v2.0.1` |
| a `feat:`                                                        | `v2.0.1` → `v2.1.0` |
| a `!` after any type, or `BREAKING CHANGE:` in the body          | `v2.1.0` → `v3.0.0` |
| only `docs:`, `chore:`, `test:`, `refactor:`, `ci:`, `build:`, … | no release          |

The rules are the `conventionalcommits` preset, which reads the `!`, with semantic-release's default rules. A `docs:` commit releases nothing, because each docs fix would otherwise make a version that changes nothing for the package's users; a README change reaches npm with the next `feat:`, `fix:` or `perf:` release. `release.presetConfig.types` lists the types the release notes show, `docs` among them, so that release's notes list the docs commits since the last tag. `preset` and `presetConfig` sit at the root of `release` in `package.json`, because the dry run's `--plugins` drops each plugin's own options.
