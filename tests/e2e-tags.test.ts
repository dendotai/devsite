// A package test that needs the built devsite program or a real `caddy run` is an e2e test, and its name carries `@devsite-node` or `@caddy`: the package's `test` script leaves those out and its `e2e` script runs only them (checks/README.md). This check fails `bun run test` when a test file that needs one holds no tag, because that test would then slow down every push, and fail with no Swift build.
import { afterAll, describe, expect, test } from "bun:test";
import { mkdtempSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const PACKAGE_TESTS = join(import.meta.dir, "..", "packages", "devsite", "tests");

// seeds: the names that start the process, or read the built program, followed through the helpers that call them. spawns: a call that starts it with no helper.
type Kind = { tag: string; seeds: string[]; spawns?: RegExp };

const DEVSITE_NODE: Kind = { tag: "@devsite-node", seeds: ["startTestNode"] };
// writeCaddyFiles takes devsite's route from the built devsite program, for a real Caddy to read.
const CADDY: Kind = {
  tag: "@caddy",
  seeds: ["writeCaddyFiles"],
  spawns: /spawn(?:Sync)?\(\s*["'`]caddy["'`],\s*\[\s*["'`]run["'`]/,
};

const startsProcess = (text: string, kind: Kind, names: Set<string>) =>
  kind.spawns?.test(text) || [...names].some((n) => new RegExp(`\\b${n}\\b`).test(text));

// The exported functions and constants of a helper module, each with its text up to the next line at the left margin that is not a closing bracket (a long parameter list ends in `) {`), as Biome formats them.
function exportedHelpers(text: string): Array<{ name: string; body: string }> {
  const declarations =
    /^export (?:async function|function|const) (\w+)[\s\S]*?(?=^[^\s)}]|$(?![\s\S]))/gm;
  return [...text.matchAll(declarations)].map((m) => ({ name: m[1] as string, body: m[0] }));
}

// The names that start the kind's process: the seeds, and each helper whose text calls one, until no new name joins.
function starters(dir: string, kind: Kind): Set<string> {
  const helpers = readdirSync(dir)
    .filter((f) => f.endsWith(".ts") && !f.endsWith(".test.ts"))
    .flatMap((f) => exportedHelpers(readFileSync(join(dir, f), "utf8")));
  const names = new Set(kind.seeds);
  for (let grew = true; grew; ) {
    grew = false;
    for (const { name, body } of helpers) {
      if (!names.has(name) && startsProcess(body, kind, names)) {
        names.add(name);
        grew = true;
      }
    }
  }
  return names;
}

// The test files in the folder that start the kind's process and hold no tag.
function untagged(dir: string, kind: Kind): string[] {
  const names = starters(dir, kind);
  return readdirSync(dir)
    .filter((f) => f.endsWith(".test.ts"))
    .sort()
    .filter((f) => {
      const text = readFileSync(join(dir, f), "utf8");
      return startsProcess(text, kind, names) && !text.includes(kind.tag);
    });
}

describe("the check", () => {
  const dirs: string[] = [];
  afterAll(() => {
    for (const dir of dirs) rmSync(dir, { recursive: true });
  });
  const folder = (files: Record<string, string>) => {
    const dir = mkdtempSync(join(tmpdir(), "e2e-tags-"));
    dirs.push(dir);
    for (const [name, text] of Object.entries(files)) writeFileSync(join(dir, name), text);
    return dir;
  };

  test("names a test file that starts a devsite node and holds no tag", () => {
    const dir = folder({
      "a.test.ts": 'test("starts one", async () => { await startTestNode(); });\n',
      "b.test.ts": 'test("starts one @devsite-node", async () => { await startTestNode(); });\n',
      "c.test.ts": 'test("starts none", () => {});\n',
    });
    expect(untagged(dir, DEVSITE_NODE)).toEqual(["a.test.ts"]);
  });

  test("follows helpers that start a devsite node through other helpers", () => {
    const dir = folder({
      "inner.ts":
        "export async function machine(\n  home: string,\n) {\n  return startTestNode(home);\n}\n",
      "outer.ts": "export function twoOf() {\n  return [machine(), machine()];\n}\n",
      "a.test.ts": 'test("two", () => { twoOf(); });\n',
    });
    expect(untagged(dir, DEVSITE_NODE)).toEqual(["a.test.ts"]);
  });

  test("follows a helper that is an exported arrow function", () => {
    const dir = folder({
      "inner.ts": "export const fresh = () => startTestNode();\n",
      "a.test.ts": 'test("one", async () => { await fresh(); });\n',
    });
    expect(untagged(dir, DEVSITE_NODE)).toEqual(["a.test.ts"]);
  });

  test("names a test file that reads devsite's route from the built program and holds no tag", () => {
    const dir = folder({
      "a.test.ts": 'test("route", () => { writeCaddyFiles(dir); });\n',
      "b.test.ts": 'test("route @caddy", () => { writeCaddyFiles(dir); });\n',
    });
    expect(untagged(dir, CADDY)).toEqual(["a.test.ts"]);
  });

  test("names a test file that runs `caddy run` and holds no tag", () => {
    const dir = folder({
      "a.test.ts": 'test("caddy", () => { spawn("caddy", ["run", "--config", f]); });\n',
      "b.test.ts": 'test("adapt", () => { spawnSync("caddy", ["adapt", "--config", f]); });\n',
    });
    expect(untagged(dir, CADDY)).toEqual(["a.test.ts"]);
  });
});

test("every package test file that starts a devsite node holds the tag @devsite-node", () => {
  expect(untagged(PACKAGE_TESTS, DEVSITE_NODE)).toEqual([]);
});

test("every package test file that runs `caddy run` or reads devsite's route holds the tag @caddy", () => {
  expect(untagged(PACKAGE_TESTS, CADDY)).toEqual([]);
});
