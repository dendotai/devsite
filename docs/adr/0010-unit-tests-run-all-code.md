---
status: accepted
---

# Unit tests run 100% of the JavaScript, in Vitest under Node, and a list holds the exceptions

## Context and Problem Statement

Nobody reads every line and every test that an agent writes. The repo needs a rule about tests that a program can check, with the same answer every time, and that covers old code and new files alike. `bun test` looks like the natural runner here, because the repo's scripts run under bun, but its coverage counts no branches.

## Considered Options

- **100% of lines, functions and branches in Vitest, with a list of exact exceptions**
- **`bun test --coverage`**: it counts lines and functions, and no branches.
- **A share of the code, such as 80%**: a new file with no test hides behind the others.
- **An outside service such as Codecov**: a token, a bot comment and a badge for a number that Vitest gives.
- **Vitest's own limits (`coverage.thresholds`)**: they leave out a file that Vitest cannot read, and stay green when a file gets better than its limit, so an old exception never shrinks.
- **Skip comments (`v8 ignore`)**: the exceptions would be spread over the code, where no one sees the list grow.

## Decision Outcome

Chosen option: "100% of lines, functions and branches in Vitest, with a list of exact exceptions", because it is the one rule with nothing to judge: code has a test, or it stands on a list that a person agreed to.

- The tests call the code under Node. The published CLI has a Node shebang and `engines.node`, and Vite runs the plugin under Node or bun, so Node is a runtime devsite's users have. The tests of `src/cli.ts` still start it with bun, and the `check` job of `ci.yml` starts the built CLI with Node 22.
- A root script runs under bun in real use, so it uses no call that only bun has. The one exception is the S3 client of `scripts/upload-app-release.ts`.
- An exception has one of two reasons: the code just connects parts, or it needs a real outside service. It names the test that starts the program and so covers the code.
- A longer list waits for an explicit yes on the PR.
- The Swift code is out: Swift Testing runs its tests, and no check counts them.
- How to work with it is in [checks/tests/README.md](../../checks/tests/README.md).

### Consequences

- Good, because a new file with no test fails the push that adds it.
- Good, because code that nothing can reach is found and deleted.
- Bad, because 100% shows that a test runs the code, and not that the test checks the right thing. A test states a behaviour someone relies on.
- Bad, because the coverage reporter is the repo's own code, which a new major of Vitest can break. Its tests run real Vitest projects.
