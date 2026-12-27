# Unit tests

Unit tests run 100% of the JavaScript and TypeScript: every line, function and branch of every source file ([ADR 0010](../../docs/adr/0010-unit-tests-run-all-code.md)). They run in Vitest. The Swift code has its own tests in Swift Testing, which this check does not count.

Each `vitest.config.ts` spreads `unitTests()` of [`unit-tests.ts`](unit-tests.ts), so `packages/devsite` and the root folders have one definition. `bun run test` checks it, so it runs before each push and in each PR. A run of one file (`bunx vitest run tests/run.test.ts` in `packages/devsite`) checks nothing, because the check starts with `--coverage`.

## What counts

- Every source file counts, and a new file counts by itself.
- Out are tests with their helpers, type declarations, and config files. `unit-tests.ts` holds the names every config leaves out; `leftOut` in a `vitest.config.ts` adds its own.
- A script that a test starts as a program counts when it runs from its own place with Node (`process.execPath`) and gets the test's environment. A program a test starts with `bun` counts nothing, and neither does a copy of a script in a temporary directory, so a script takes the project's root as an input.
- A file that Vitest cannot read fails the check. Vitest itself leaves such a file out and stays green.

## A line that no test runs

The check names the file, the count and the lines. In this order:

- Write the test of the behaviour that needs the line. A test that only runs the code proves nothing.
- Keep safety code: a missing element or file, a fallback, a limit on steps, an answer to a broken input. Write the test that makes the state. "No test reaches it" and "the types say it cannot be" are no proof.
- Delete the line only when nothing can reach it. A comment that skips code (`v8 ignore`) fails the check.
- Write an exception, for two reasons only: the code just connects parts, or it needs a real outside service.

## A warning in a test

A test fails when it prints a `console.warn` or a `console.error` that nothing expects, because a warning in a green run is read by no one: Vitest hides it when an agent runs the tests. [`vitest.setup.ts`](vitest.setup.ts) does it in `packages/devsite` and in the root folders. In this order:

- Fix the cause: the code, or a test that hands it data devsite never gets.
- When the test is about the warning, replace the call and check it: `const logged = vi.spyOn(console, "error").mockImplementation(() => {})`, then `expect(logged)`.
- When a library logs what a test does on purpose, add the line to `expectedWarnings` in the `vitest.config.ts` that runs the test, with its reason. `text` is a part of the line, long enough to match no other warning. A listed line passes in every test of that config, so a line of devsite's own code is never listed.

It does not see what Node prints itself (`ExperimentalWarning`), or the output of a program that a test starts.

## Exceptions

`exceptions` in a `vitest.config.ts` is the one list:

```ts
exceptions: {
  "src/cli.ts": {
    reason: "connects parts",
    test: "tests/cli.test.ts",
    lines: 1,
  },
},
```

`test` is the file of the test that starts the program and so covers the code. The numbers are exact: the check fails when the file gets worse and when it gets better, so the list only shrinks.

A PR that adds an exception, raises a number, or leaves out more files gets the label `needs-human` and waits for an explicit yes. The `unit-test-exceptions` job of `ci.yml` finds it with `longer-exceptions.mjs`.

## The programs of this machine

A test never reaches the Caddy, dnsmasq, Tailscale, Keychain, Homebrew or devsite node this machine really runs. `packages/devsite/tests/setup.ts` points each of them at a closed port, a program that fails or an empty directory, and Vitest runs it before each test file (`setupFiles` in `packages/devsite/vitest.config.ts`). `packages/devsite/tests/setup.test.ts` fails when one of them is gone.

## A program that a test starts

A test that needs a fake program (a `gh` that answers from a file) writes it with `writeProgram` of [`programs.mjs`](programs.mjs), never with `writeFileSync` and `chmodSync`: macOS checks each new program file at its first start, which takes over 100 ms, and `writeProgram` keeps one file per text for the whole run. What differs per test goes to the program through its environment, because another text is another file. A test file that starts many programs runs its tests beside each other: `describe.concurrent`, with `runProgram` in place of `spawnSync`.

## The temporary directory

[`one-temporary-directory.ts`](one-temporary-directory.ts) points `TMPDIR` at one directory per run and deletes it at the end. A test calls `mkdtempSync(join(tmpdir(), "…"))` and needs no cleanup, and a failed test leaves nothing behind. A run stopped by force cannot delete its directory, so the next run does.
