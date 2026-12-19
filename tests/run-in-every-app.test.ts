// The root commands reach every project through scripts/run-in-every-app.mjs, run here on a throwaway monorepo: a project with a package.json, one with only scripts/<task>, and one with neither.
import { afterAll, expect, setDefaultTimeout, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

const SCRIPT = join(import.meta.dir, "..", "scripts", "run-in-every-app.mjs");

// Each run starts a fresh bun, which then starts the project's task: on a busy machine (the pre-push hook runs right after typecheck) one test with two runs took more than bun's default 5 s.
setDefaultTimeout(30_000);

const repos: string[] = [];
afterAll(() => {
  for (const dir of repos) rmSync(dir, { recursive: true });
});

// Each project's `test` writes a file named after the project, so a run shows which ones ran.
function monorepo({ swiftFails = false } = {}) {
  const root = mkdtempSync(join(tmpdir(), "run-in-every-app-"));
  repos.push(root);
  mkdirSync(join(root, "packages", "web"), { recursive: true });
  writeFileSync(
    join(root, "packages", "web", "package.json"),
    JSON.stringify({ name: "@acme/web", scripts: { test: "touch ../../ran-web" } }),
  );
  mkdirSync(join(root, "apps", "mac", "scripts"), { recursive: true });
  const swiftTest = join(root, "apps", "mac", "scripts", "test");
  writeFileSync(swiftTest, `#!/bin/sh\ntouch ../../ran-mac\nexit ${swiftFails ? 3 : 0}\n`);
  chmodSync(swiftTest, 0o755);
  mkdirSync(join(root, "apps", "docs"), { recursive: true });
  return root;
}

const run = (root: string, ...args: string[]) =>
  spawnSync("bun", [SCRIPT, ...args], { cwd: root, encoding: "utf8" });

const ran = (root: string, name: string) => existsSync(join(root, `ran-${name}`));

test("a task runs in a project with a package.json and in one with only scripts/<task>", () => {
  const root = monorepo();
  const result = run(root, "test");
  expect(result.status).toBe(0);
  expect(ran(root, "web")).toBe(true);
  expect(ran(root, "mac")).toBe(true);
});

test("a project that has no such task is skipped", () => {
  const root = monorepo();
  expect(run(root, "lint").status).toBe(0);
});

test("a project name runs the task in that project alone, by folder or by package name", () => {
  const byFolder = monorepo();
  expect(run(byFolder, "test", "web").status).toBe(0);
  expect([ran(byFolder, "web"), ran(byFolder, "mac")]).toEqual([true, false]);
  const byPackage = monorepo();
  expect(run(byPackage, "test", "@acme/web").status).toBe(0);
  expect([ran(byPackage, "web"), ran(byPackage, "mac")]).toEqual([true, false]);
});

test("a failing project fails the run with its exit code", () => {
  const root = monorepo({ swiftFails: true });
  const result = run(root, "test");
  expect(result.status).toBe(3);
  expect(result.stderr).toContain("apps/mac");
});

test("a project name that matches no project fails the run", () => {
  const root = monorepo();
  const result = run(root, "test", "nope");
  expect(result.status).toBe(2);
  expect(result.stderr).toContain("nope");
});
