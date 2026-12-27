import { existsSync, readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";
import { describe, expect, test } from "vitest";
import { parse } from "yaml";

const ROOT = join(import.meta.dirname, "../..");
const readPackage = (dir) => JSON.parse(readFileSync(join(dir, "package.json"), "utf8"));
const ROOT_PACKAGE = readPackage(ROOT);

const WORKFLOWS = join(ROOT, ".github/workflows");
const workflow = (file) => parse(readFileSync(join(WORKFLOWS, file), "utf8"));
const FILES = readdirSync(WORKFLOWS);
// One line per command; a `run: |` step holds one command per line.
const commands = (file) =>
  Object.values(workflow(file).jobs)
    .flatMap((job) => job.steps ?? [])
    .flatMap((step) => (step.run ?? "").split("\n"))
    .map((line) => line.trim());

// A project with no `package.json` (the Swift app) has an executable `scripts/<task>` in place of a script: scripts/run-in-every-app.mjs.
const PROJECTS = ["apps", "packages"].flatMap((group) =>
  readdirSync(join(ROOT, group), { withFileTypes: true })
    .filter((entry) => entry.isDirectory())
    .map((entry) => {
      const path = join(group, entry.name);
      const hasPackage = existsSync(join(ROOT, path, "package.json"));
      const scripts = hasPackage ? (readPackage(join(ROOT, path)).scripts ?? {}) : null;
      return { name: entry.name, path, scripts };
    }),
);

// CI runs a project's tests only from a step that names the project, so a project without one has tests that never run there.
describe("a CI step runs the tests of each project", () => {
  for (const { name, path, scripts } of PROJECTS) {
    if (scripts === null) {
      if (!existsSync(join(ROOT, path, "scripts/test"))) continue;
      test(`${path}: scripts/test`, () => {
        expect(commands("ci.yml")).toContain(`${path}/scripts/test`);
      });
      continue;
    }
    for (const [script, rootScript, file] of [
      ["test", "test:apps", "ci.yml"],
      ["e2e", "e2e", "e2e.yml"],
    ]) {
      if (!scripts[script]) continue;
      test(`${path}: ${script}`, () => {
        expect(commands(file)).toContain(`bun run ${rootScript} ${name}`);
      });
    }
  }
});

test("each `bun run` step names a root script that exists", () => {
  const wrong = FILES.flatMap((file) =>
    commands(file)
      .map((line) => line.match(/^bun run ([\w:-]+)/)?.[1])
      .filter((script) => script && !ROOT_PACKAGE.scripts[script])
      .map((script) => `${file}: ${script}`),
  );
  expect(wrong).toEqual([]);
});

// A job with no limit runs for GitHub's six hours when a step hangs.
describe("time limits", () => {
  for (const file of FILES) {
    for (const [name, job] of Object.entries(workflow(file).jobs)) {
      test(`\`${name}\` in ${file} has \`timeout-minutes\``, () => {
        expect(job["timeout-minutes"]).toBeTypeOf("number");
      });
    }
  }
});

// A path filter belongs to a whole workflow. `commitlint` reads a PR's commits, not its files, `lint` checks the format of Markdown too, and `release-blockers` holds back a release of docs alone, so the workflow of each has no filter and a PR that changes only docs still gets them.
for (const job of ["commitlint", "lint", "release-blockers"]) {
  test(`the workflow of \`${job}\` has no path filter`, () => {
    const triggers = readdirSync(WORKFLOWS)
      .map(workflow)
      .filter(({ jobs }) => jobs[job])
      .flatMap(({ on }) => Object.values(on));
    expect(triggers).not.toHaveLength(0);
    const filters = triggers.flatMap((trigger) =>
      Object.keys(trigger ?? {}).filter((key) => key.startsWith("paths")),
    );
    expect(filters).toEqual([]);
  });
}

// `build` builds the npm package on any system; `build:app` needs macOS, so it runs by its own name.
const RUN_BY_NAME = ["build:app"];

describe("script trees", () => {
  const packages = PROJECTS.filter(({ scripts }) => scripts);
  for (const { name, scripts } of [{ name: "root", ...ROOT_PACKAGE }, ...packages]) {
    const words = (command) => command.split(/\s+/).map((word) => word.replace(/['"]/g, ""));

    // A glob (`'e2e:*'`) matches across colons, so it also runs each parent below it, and their leaves run more than once. A parent names each child.
    test(`${name}: no script runs a script glob`, () => {
      const globs = Object.entries(scripts).filter(([, command]) =>
        words(command).some((word) => word.endsWith(":*")),
      );
      expect(globs).toEqual([]);
    });

    for (const child of Object.keys(scripts).filter((script) => !RUN_BY_NAME.includes(script))) {
      const parent = child.slice(0, Math.max(child.lastIndexOf(":"), 0));
      if (!scripts[parent]) continue;
      test(`${name}: \`${parent}\` reaches \`${child}\``, () => {
        expect(words(scripts[parent])).toContain(child);
      });
    }
  }
});
