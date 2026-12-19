#!/usr/bin/env bun
// Run one task in every project under apps/ and packages/, or in the one project named.
//
//   bun scripts/run-in-every-app.mjs <task> [<project>]
//
// A project with a package.json runs its script of that name; one with none runs its executable scripts/<task>, because an app in another language (the Swift app in apps/macos) keeps its own tools and gets no package.json. A project with neither is skipped. <project> is a folder name or a package.json name. The first failure stops the run with its exit code.
import { spawnSync } from "node:child_process";
import { accessSync, constants, existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join } from "node:path";

const [task, wanted] = process.argv.slice(2);
if (task === undefined) {
  console.error("usage: bun scripts/run-in-every-app.mjs <task> [<project>]");
  process.exit(2);
}

const isExecutable = (file) => {
  try {
    accessSync(file, constants.X_OK);
    return true;
  } catch {
    return false;
  }
};

const projects = ["apps", "packages"].flatMap((group) =>
  existsSync(group)
    ? readdirSync(group)
        .sort()
        .map((folder) => join(group, folder))
        .filter((dir) => statSync(dir).isDirectory())
    : [],
);

const packageOf = (dir) => {
  const file = join(dir, "package.json");
  return existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : null;
};

const chosen = projects.filter((dir) => {
  if (wanted === undefined) return true;
  return dir.split("/").at(-1) === wanted || packageOf(dir)?.name === wanted;
});
if (wanted !== undefined && chosen.length === 0) {
  console.error(`run-in-every-app: no project in apps/ or packages/ is named ${wanted}`);
  process.exit(2);
}

for (const dir of chosen) {
  const pkg = packageOf(dir);
  let command = null;
  if (pkg !== null) {
    if (pkg.scripts?.[task] !== undefined) command = ["bun", ["run", task]];
  } else if (isExecutable(join(dir, "scripts", task))) {
    command = [`./scripts/${task}`, []];
  }
  if (command === null) continue;
  console.error(`› ${dir}: ${task}`);
  const result = spawnSync(command[0], command[1], { cwd: dir, stdio: "inherit" });
  if (result.status !== 0) {
    console.error(`run-in-every-app: ${task} failed in ${dir}`);
    process.exit(result.status ?? 1);
  }
}
