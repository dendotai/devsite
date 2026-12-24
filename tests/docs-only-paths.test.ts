import { readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, test } from "vitest";
import { parse } from "yaml";

// GitHub Actions cannot share a trigger between workflow files, so each workflow holds its own copy of the list.
const DOCS_ONLY = ["**.md", "docs/**", "LICENSE", ".gitignore", ".editorconfig"];

type Trigger = { paths?: string[]; "paths-ignore"?: string[] } | null;
const triggers = (file: string): Record<string, Trigger> =>
  (
    parse(readFileSync(join(import.meta.dirname, "..", ".github/workflows", file), "utf8")) as {
      on: Record<string, Trigger>;
    }
  ).on;

describe("a workflow that reads no docs skips a docs-only change", () => {
  for (const file of ["ci.yml", "e2e.yml", "codeql.yml"]) {
    test(file, () => {
      const on = triggers(file);
      if (file === "ci.yml") {
        // A Swift test reads the module table in CLAUDE.md, so a change to that file alone still runs it.
        expect(on.pull_request?.paths).toEqual([
          "**",
          ...DOCS_ONLY.map((path) => `!${path}`),
          "CLAUDE.md",
        ]);
      } else {
        expect(on.pull_request?.["paths-ignore"]).toEqual(DOCS_ONLY);
      }
      expect(on.push?.["paths-ignore"]).toEqual(DOCS_ONLY);
    });
  }
});

// Biome checks Markdown, commitlint reads the PR's commits and title, and an open `blocks-release` issue must hold every release PR.
describe("a workflow that a docs-only PR needs has no path list", () => {
  for (const file of ["lint.yml", "commits.yml", "release-blockers.yml"]) {
    test(file, () => {
      const on = triggers(file);
      expect(on.pull_request?.paths).toBeUndefined();
      expect(on.pull_request?.["paths-ignore"]).toBeUndefined();
    });
  }
});
