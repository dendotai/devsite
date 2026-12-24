import { defineConfig } from "vitest/config";
import { unitTests } from "./checks/tests/unit-tests.ts";

// The top-level folders that hold scripts (`CLAUDE.md`, "Layout"). `apps/` and `packages/` run their own tests.
const FOLDERS = ["checks", "maintenance", "scripts", "setup"];

export default defineConfig({
  test: {
    ...unitTests({
      source: FOLDERS.map((folder) => `${folder}/**/*.{mjs,ts}`),
      exceptions: {
        // Only bun has the S3 client, so the test starts the script with bun, and that run is not counted.
        "scripts/upload-app-release.ts": {
          reason: "needs an outside service",
          test: "tests/upload-app-release.test.ts",
          lines: 3,
          branches: 1,
        },
      },
    }),
    include: [...FOLDERS, "tests"].map((folder) => `${folder}/**/*.test.{mjs,ts}`),
    // Many of these tests start git, bun or Biome, which take seconds on a busy machine.
    testTimeout: 20_000,
  },
});
