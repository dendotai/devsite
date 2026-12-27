# Setup

Sets up once what GitHub keeps outside the repo's files.

`github-repo-settings.mjs` sets the GitHub repo settings, from `github-repo-settings.json`. It needs `gh` signed in as a repo admin, and a rerun changes only what differs. Script, because a wrong setting shows no error:

```bash
bun setup/github-repo-settings.mjs           # set the settings on the repo of this folder
bun setup/github-repo-settings.mjs --check   # change nothing; fail on each difference
```

It sets:

- The merge rules, through the repo settings and two rulesets: a feature PR squashes into `dev`, so `dev` gets one commit per PR with the linted PR title as its subject; a release PR takes a merge commit into `main`, because semantic-release reads each commit's prefix.
- Wiki and Projects off: docs live in the repo's files, and work lives in issues.
- Dependabot alerts and the dependency graph on: Renovate reads the alerts for its `[SECURITY]` PRs, and the `dependency-submission` workflow fails on each push to `dev` while either is off, because GitHub refuses its snapshot ([maintenance/updates/README.md](../maintenance/updates/README.md#security-advisories)). The alerts can be on while the graph is off, so the script checks each. When the graph stays off after the script's call, it prints the repo's Advanced Security settings page, where the "Dependency graph" switch turns it on.
- Dependabot security-fix PRs off: the weekly Renovate run opens the security PRs.
- Required pinning of actions to a full-length commit SHA, so a workflow that names an action by a tag does not run.
- On each GitHub environment the repo has, the branch that may deploy to it: `main` to `prod` and `dev` to `dev`, so a run on another branch reads none of its values.
- Every label the workflows put on, look for or take off an issue or a PR ([docs/agents/triage-labels.md](../docs/agents/triage-labels.md)), because `gh` fails on a label the repo lacks. `github-repo-settings.test.mjs` fails when a workflow names a label the file lacks.
- The label `stack`, which marks work that comes from the Stack template.
- Secret scanning with push protection. A made-up secret in test code raises no alert, because [`.github/secret_scanning.yml`](../.github/secret_scanning.yml) keeps scanning off test source files.
- Private vulnerability reporting.
- Issues and pull requests opened by collaborators only, because an AI agent reads those texts and can take an order hidden in one for a real one. Anyone can still report a security fault through private vulnerability reporting, and comment on an open issue.

The repo has no `SECURITY.md`: its security policy is the organization's, in [dendotai/.github](https://github.com/dendotai/.github), and GitHub shows it under the Security tab of each repo of the organization that has no `SECURITY.md` of its own. The policy sends a reporter to the private vulnerability reporting form.

CodeQL default setup stays off, because [`.github/workflows/codeql.yml`](../.github/workflows/codeql.yml) is the advanced setup, and GitHub runs only one of the two. An About box with no description or topics is reported and never written: `gh repo edit --description … --add-topic …` fills it.

One step has no API: on the repo page, open the gear next to About and untick Packages and Deployments. It is done once, in a browser signed in as a repo admin.

## Assignee of the issues and PRs workflows open

Each issue and PR a workflow opens (a red or stalled run on `dev`, an advisory, a missed version pin, Renovate's updates) is assigned to the login in the organization variable `WORKFLOW_DEFAULT_ASSIGNEE`. With no value, they open with no assignee. With a login GitHub cannot assign, a `gh issue create` step opens the issue, then fails and names the login.

```bash
gh variable set WORKFLOW_DEFAULT_ASSIGNEE --org <org> --visibility all --body <login>
```
