import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { expect, test } from "vitest";
import { parse } from "yaml";

const GITHUB = join(import.meta.dirname, "../../.github");
const script = (name, dir) => spawnSync(join(GITHUB, "codeql", name), [dir], { encoding: "utf8" });

/** A directory with one SARIF file, as CodeQL's analyze step writes it. */
function sarifWith(...results) {
  const dir = mkdtempSync(join(tmpdir(), "codeql-"));
  writeFileSync(join(dir, "javascript.sarif"), JSON.stringify({ runs: [{ results }] }));
  return dir;
}
const finding = (ruleId, suppressions) => ({
  ruleId,
  message: { text: "A finding.\nMore text." },
  locations: [
    { physicalLocation: { artifactLocation: { uri: "src/a.ts" }, region: { startLine: 7 } } },
  ],
  suppressions,
});
const EXCUSED = finding("js/excused", [{ kind: "inSource" }]);

test("a finding that a comment excuses is dropped, and any other fails the job with its place", () => {
  const dir = sarifWith(EXCUSED, finding("js/real"));
  expect(script("drop-excused-findings.sh", dir).status).toBe(0);
  const { status, stdout } = script("fail-on-findings.sh", dir);
  expect(status).toBe(1);
  expect(stdout).toContain("js/real src/a.ts:7 A finding.\n");
  expect(stdout).not.toContain("js/excused");
});

test("a scan with no finding left passes", () => {
  const dir = sarifWith(EXCUSED);
  script("drop-excused-findings.sh", dir);
  expect(script("fail-on-findings.sh", dir)).toMatchObject({ status: 0, stdout: "" });
});

test("CodeQL skips the test files that secret scanning skips", () => {
  const ignored = (path) => parse(readFileSync(join(GITHUB, path), "utf8"))["paths-ignore"];
  expect(ignored("codeql/codeql-config.yml")).toEqual(ignored("secret_scanning.yml"));
});
