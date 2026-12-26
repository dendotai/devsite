import { spawnSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { describe, expect, test } from "vitest";

const ROOT = join(import.meta.dirname, "../..");
const BIOME = join(ROOT, "node_modules/.bin/biome");

// No two paths may differ only in case: a Mac ignores case, so the second file would overwrite the first.
const PASS = [
  "apps/macos/AppIcon.svg",
  "apps/macos/Sources/DevsiteNode/offline.html",
  "packages/devsite/src/node-api.ts",
  "packages/devsite/src/vite.types.d.mts",
  "packages/devsite/tests/scenario-record.test.ts",
  ".claude/hooks/block-pr-until-title-passes-commitlint.mjs",
];

const FAIL = [
  "apps/macos/MenuIcon.svg",
  "packages/devsite/src/hostName.ts",
  "packages/devsite/src/port_check.mjs",
  "packages/devsite/tests/SetupSteps.test.ts",
];

// Each path is an empty file in a scratch directory, linted under the repo's `linter` and `overrides`, because the rule reads only a file's name and its directory, and a real misnamed file would fail `bun run lint`.
function flagged(paths) {
  const { linter, overrides } = JSON.parse(readFileSync(join(ROOT, "biome.json"), "utf8"));
  const dir = mkdtempSync(join(tmpdir(), "file-names-"));
  try {
    writeFileSync(join(dir, "biome.json"), JSON.stringify({ linter, overrides }));
    for (const path of paths) {
      mkdirSync(join(dir, dirname(path)), { recursive: true });
      writeFileSync(join(dir, path), "");
    }
    const { stdout } = spawnSync(
      BIOME,
      ["lint", "--reporter=json", "--max-diagnostics=none", ...paths],
      { cwd: dir, encoding: "utf8" },
    );
    return JSON.parse(stdout)
      .diagnostics.filter(({ category }) => category === "lint/style/useFilenamingConvention")
      .map(({ location }) => location.path)
      .sort();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

describe("file names", () => {
  test("lint flags each file whose name breaks the form of its directory", () => {
    expect(flagged([...PASS, ...FAIL])).toEqual([...FAIL].sort());
  });
});
