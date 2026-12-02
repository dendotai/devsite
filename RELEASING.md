# Releasing

@den-ai/devsite is published to npm by CI. No release step runs on a laptop, and no version number is ever written by hand.

## How a release happens

1. Feature PRs merge into `dev`. Releasable work accumulates there — nothing is published until a promotion.
2. Open a PR from `dev` into `main`:
   - title: `Release TBD` — the version does not exist yet, it is computed during the publish run;
   - body: `## What's Changed` with the commits since the last release tag (short hash + subject + PR reference; merge commits excluded).
3. Merge that PR **with a merge commit — never squash**. The commit prefixes are the version input; a squash would replace them with the PR title and release nothing.
4. The push to `main` runs `.github/workflows/publish.yml`:
   - the full CI gate again (typecheck, lint, tests, Node smoke run of the built CLI);
   - `semantic-release@26.0.1` computes the version from the commits since the last tag: `fix:` → patch, `feat:` → minor, a `!` after the type (`feat!:`, `fix(cli)!:`) or a `BREAKING CHANGE:` footer → major; other prefixes release nothing;
   - npm publish via trusted publishing (OIDC — no tokens exist anywhere), with provenance; semantic-release publishes `packages/devsite` (its `pkgRoot`), and that package's `prepack` copies the root `README.md` and `LICENSE` into it and builds `dist/cli.js`, so the published bin runs under plain Node;
   - the `vX.Y.Z` tag is pushed and the GitHub release notes are written;
   - the merged PR is retitled to `Release vX.Y.Z`;
   - the `app` job, on a macOS runner in the `prod` environment, builds `devsite.app` at that version (`apps/macos/build.sh`), signs it with the Developer ID certificate, starts the node from it and asks `GET /status`, notarizes it, and attaches `devsite.app.zip` to the release. A node that does not answer fails the job before the upload.

## Invariants

- `packages/devsite/package.json` stays at `0.0.0` on purpose. The real version lives in git tags and on npm. Never bump it by hand.
- Never push a `v*` tag by hand.
- commitlint checks every commit and the title of every PR into `dev`, so the version math never meets a malformed commit message. A squash merge of a PR with two or more commits writes the PR title as the commit subject.
- semantic-release runs at one exact version, named in `publish.yml` and in the `semantic-release-dry-run` job of `ci.yml`, on the Node that `devEngines.runtime` in `packages/devsite/package.json` names. `engines.node` is the promise to users, and the `check` job's plain-Node run proves it. That job dry-runs it on every PR, so a version that cannot load the release config fails its own PR.
- Renovate's weekly PR bumps every `semantic-release@` line and `conventional-changelog-conventionalcommits`, the release config's preset, together, because the preset must match the changelog writer semantic-release ships.
- A promotion with nothing releasable (only `chore:`/`ci:`/`docs:` commits) is harmless: the workflow exits without publishing, and the PR keeps its `Release TBD` title.
