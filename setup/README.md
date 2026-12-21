# Setup

Sets up once what GitHub keeps outside the repo's files.

`github-repo-settings.mjs` sets the GitHub repo settings, from `github-repo-settings.json`. It needs `gh` signed in as a repo admin, and a rerun changes only what differs:

```bash
bun setup/github-repo-settings.mjs           # set the settings on the repo of this folder
bun setup/github-repo-settings.mjs --check   # change nothing; fail on each difference
```

It sets:

- The merge rules, through the repo settings and two rulesets: a feature PR squashes into `dev`, so `dev` gets one commit per PR with the linted PR title as its subject; a release PR takes a merge commit into `main`, because semantic-release reads each commit's prefix.
- Wiki and Projects off: docs live in the repo's files, and work lives in issues.
- Dependabot alerts on: Renovate reads them for its `[SECURITY]` PRs ([maintenance/updates/README.md](../maintenance/updates/README.md#security-advisories)).
- Dependabot security-fix PRs off: the weekly Renovate run opens the security PRs.
- Required pinning of actions to a full-length commit SHA, so a workflow that names an action by a tag does not run.
- The label `stack`, which marks work that comes from the Stack template.
- Secret scanning with push protection. A made-up secret in test code raises no alert, because [`.github/secret_scanning.yml`](../.github/secret_scanning.yml) keeps scanning off test source files.
- Private vulnerability reporting.

CodeQL default setup stays off, because [`.github/workflows/codeql.yml`](../.github/workflows/codeql.yml) is the advanced setup, and GitHub runs only one of the two. An About box with no description or topics is reported and never written: `gh repo edit --description … --add-topic …` fills it.
