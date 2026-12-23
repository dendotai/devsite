import { describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { copyFileSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";

const ROOT = join(import.meta.dirname, "../..");
const BIOME = join(ROOT, "node_modules/.bin/biome");
const PLUGIN = join(import.meta.dirname, "time-without-zone.grit");
const SAMPLE = join(import.meta.dirname, "time-without-zone.sample.ts");

function flaggedLines(file, cwd) {
  const result = spawnSync(BIOME, ["lint", "--reporter=json", "--max-diagnostics=none", file], {
    cwd,
    encoding: "utf8",
  });
  return JSON.parse(result.stdout)
    .diagnostics.filter((d) => d.category === "plugin")
    .map((d) => d.location.start.line);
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
      const callLines = readFileSync(SAMPLE, "utf8")
        .split("\n")
        .flatMap((line, index) => (/toLocale|Intl\b/.test(line) ? [index + 1] : []));
      expect(callLines.length).toBe(11);
      expect(flaggedLines("sample.ts", dir)).toEqual(callLines);
      // A script in a page runs in the viewer's browser, where the local time is right.
      writeFileSync(
        join(dir, "page.html"),
        "<script>\n  document.title = new Date().toLocaleString();\n</script>\n",
      );
      expect(flaggedLines("page.html", dir)).toEqual([]);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
