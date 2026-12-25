import { join } from "node:path";

export type Exception = {
  /** The code only connects parts, or it needs a real outside service. No other reason counts. */
  reason: "connects parts" | "needs an outside service";
  /** The file of the test that starts the program and so covers the code, relative to the workspace. */
  test: string;
  /** Exactly what no unit test runs. */
  lines?: number;
  functions?: number;
  branches?: number;
};

export type ExpectedWarning = {
  /** A part of the line, long enough to match no other warning. */
  text: string;
  /** Why the tests print it, and why it is no fault. */
  reason: string;
};

type Options = {
  /** Globs of the source files that count. */
  source?: string[];
  /** Globs of files that do not count: generated files and test helpers. */
  leftOut?: string[];
  /** One line per file, named by its path in the workspace. The list only gets shorter: a longer one waits for an explicit yes on the PR. */
  exceptions?: Record<string, Exception>;
  /** The warnings that tests print and that are no fault. Every other `console.warn` or `console.error` fails its test. */
  expectedWarnings?: ExpectedWarning[];
};

const NEVER_SOURCE = [
  "**/node_modules/**",
  "**/coverage/**",
  "**/dist/**",
  "**/e2e/**",
  "**/_generated/**",
  "**/*.d.ts",
  "**/*.gen.ts",
  "**/*.test.*",
  "**/*.spec.*",
  "**/*.fixture.*",
  "**/*.stub.*",
  "**/*.sample.*",
  "**/*.config.*",
  "**/vitest.setup.*",
];

/** The part of a Vitest config that every workspace shares: 100% of the code, no unexpected warning, and one temporary directory per run (README.md). */
export function unitTests({
  source = ["**/*.{js,jsx,mjs,ts,tsx}"],
  leftOut = [],
  exceptions = {},
  expectedWarnings = [],
}: Options = {}) {
  const exclude = [...NEVER_SOURCE, ...leftOut];
  return {
    setupFiles: [join(import.meta.dirname, "vitest.setup.ts")],
    provide: { expectedWarnings: expectedWarnings.map(({ text }) => text) },
    globalSetup: [join(import.meta.dirname, "one-temporary-directory.ts")],
    // By default the workspaces share one cache, and a run that empties it after an install fails the runs beside it.
    fsModuleCachePath: "node_modules/.vitest-cache",
    // A test that takes a second alone can pass the default of 5 seconds when other work shares the machine.
    testTimeout: 30_000,
    coverage: {
      provider: "v8" as const,
      include: source,
      exclude,
      // A script that a test starts with Node counts too.
      autoAttachSubprocess: true,
      // Vitest passes the options to a reporter of its own path too, and its types allow them only for the built-in names.
      reporter: [
        [
          join(import.meta.dirname, "full-coverage-reporter.mjs"),
          { include: source, exclude, exceptions },
        ],
      ] as unknown as [string][],
    },
  };
}
