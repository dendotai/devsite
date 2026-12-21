import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const ROOT = join(import.meta.dir, "../..");
const BIOME = join(ROOT, "node_modules/.bin/biome");
const PLUGIN = join(import.meta.dir, "time-without-zone.grit");
const SAMPLE = join(import.meta.dir, "time-without-zone.sample.ts");

function lint(args, cwd) {
  const result = spawnSync(BIOME, ["lint", "--reporter=json", "--max-diagnostics=none", ...args], {
    cwd,
    encoding: "utf8",
  });
  const { diagnostics } = JSON.parse(result.stdout);
  return diagnostics.filter((d) => d.category === "plugin");
}

describe("time-without-zone plugin", () => {
  // Biome skips plugins for text on standard input, and the repo's `biome.json` keeps the sample out of `bun run lint`, so the sample is linted in a scratch folder under a copy of the repo's config, with the plugin path made absolute.
  test("the repo's config flags every call in the sample", () => {
    const config = JSON.parse(readFileSync(join(ROOT, "biome.json"), "utf8"));
    const entry = config.plugins?.find((plugin) => resolve(ROOT, plugin.path) === PLUGIN);
    expect(entry).toBeDefined();
    const dir = mkdtempSync(join(tmpdir(), "time-without-zone-"));
    try {
      copyFileSync(SAMPLE, join(dir, "sample.ts"));
      writeFileSync(
        join(dir, "biome.json"),
        JSON.stringify({ linter: config.linter, plugins: [{ ...entry, path: PLUGIN }] }),
      );
      const pluginDiagnostics = lint(["sample.ts"], dir);
      const flaggedLines = pluginDiagnostics.map((d) => d.location.start.line);
      const callLines = readFileSync(SAMPLE, "utf8")
        .split("\n")
        .flatMap((line, index) => (/toLocale|Intl\b/.test(line) ? [index + 1] : []));
      expect(callLines.length).toBe(11);
      expect(flaggedLines).toEqual(callLines);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
