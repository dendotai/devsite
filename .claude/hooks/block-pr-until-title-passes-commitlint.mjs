// Claude Code `PreToolUse` hook (.claude/settings.json): blocks a `gh pr create` or `gh pr edit` whose title fails commitlint. A squash merge writes the title with ` (#<number>)` after it as the commit on `dev`, and the `commits` workflow lints that line; the `commit-msg` hook never sees a title typed into `gh`. When the hook itself breaks, the call goes through, and the workflow still reads the title.
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { programsIn, pullRequestCall } from "./shell-commands.mjs";

const ROOT = join(import.meta.dirname, "../..");
// Four digits for every PR, so the hook asks GitHub nothing.
const NUMBER = " (#9999)";

const ownerOf = (repo) => repo.trim().split(/[/:]/).at(-2);

/** Another owner's repo has title rules of its own. */
function isAnotherOwners(repo) {
  if (!repo) return false;
  const origin = spawnSync("git", ["remote", "get-url", "origin"], { cwd: ROOT, encoding: "utf8" });
  return ownerOf(repo) !== ownerOf(origin.stdout);
}

const { tool_input } = JSON.parse(readFileSync(0, "utf8"));
const faults = [];
for (const { title, repo } of programsIn(tool_input.command).map(
  (call) => pullRequestCall(call) ?? {},
)) {
  // A release PR is no squash merge, and nothing lints its title (RELEASING.md).
  if (!title || /^Release (TBD|v\d)/.test(title) || isAnotherOwners(repo)) continue;
  const { stdout } = spawnSync("bunx", ["--no-install", "commitlint"], {
    cwd: ROOT,
    input: `${title}${NUMBER}`,
    encoding: "utf8",
  });
  // With no such mark, commitlint did not run.
  if (stdout?.includes("✖")) faults.push(stdout.trim());
}
if (faults.length > 0) {
  console.error(
    `commitlint refuses this PR title. The squash merge writes it on \`dev\` with the PR's number after it, which the hook counts as \`${NUMBER}\`, so a title has at most ${100 - NUMBER.length} characters. Fix the title and run the command again:\n${faults.join("\n")}`,
  );
  process.exit(2);
}
