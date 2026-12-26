// Claude Code `PreToolUse` hook (.claude/settings.json): blocks a `gh pr create`, and a `git push` to a branch with an open PR, into `dev` or the release branch while a job of checks/ci/after-merge-jobs.json is red on `dev` (get-failed-dev-jobs.sh). The branch fixes the job first, so the job runs about once before a merge: the PR's CI runs it (choose-jobs.sh) and shows the fix.
// The PR goes through once its body holds the URL of each failed run. The hook runs no check itself: its message names the job's `localCheck`. When GitHub cannot be read, the call goes through with a notice.
import { spawnSync } from "node:child_process";
import { existsSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { programsIn, pullRequestCall } from "./shell-commands.mjs";

const GATE = ".github/actions/choose-jobs/get-failed-dev-jobs.sh";
const LIST = "checks/ci/after-merge-jobs.json";

const { tool_input, cwd } = JSON.parse(readFileSync(0, "utf8"));
const notices = [];

/** What a program prints; `undefined`, with a notice, when it fails. */
function read(root, program, ...args) {
  const { status, stdout, stderr, error } = spawnSync(program, args, {
    cwd: root,
    encoding: "utf8",
  });
  if (status === 0) return stdout.trim();
  notices.push(`\`${[program, ...args.slice(0, 2)].join(" ")}\` failed: ${error ?? stderr.trim()}`);
}

function git(directory, ...args) {
  return spawnSync("git", ["-C", directory, ...args], { encoding: "utf8" }).stdout?.trim();
}

/** Another repo's PR says nothing about this repo's `dev`. */
function isAnotherRepo(root, repo) {
  const name = repo?.split(/[/:]/).slice(-2).join("/");
  const origin = git(root, "remote", "get-url", "origin").replace(/\.git$/, "");
  return name !== undefined && !origin.endsWith(name);
}

// The options of `git` and of `git push` whose value is the next word.
const WITH_VALUE = new Set("-C -c --git-dir --work-tree --namespace -o --push-option".split(" "));

/** The `directory` that a `git push` names with `-C`, and the `branches` it pushes to, `HEAD` for the current one; nothing for any other program. */
function pushCall({ program, args }) {
  if (program !== "git") return undefined;
  const names = [];
  let directory;
  for (let i = 0; i < args.length; i++) {
    if (args[i] === "-C") directory = args[i + 1];
    if (WITH_VALUE.has(args[i])) i++;
    else if (!args[i]?.startsWith("-")) names.push(args[i]);
  }
  const [subcommand, , ...refs] = names;
  if (subcommand !== "push") return undefined;
  // `+local:refs/heads/remote`; a branch that the shell builds is taken as the current one.
  const branches = refs.map(
    (ref) =>
      ref
        ?.replace(/^\+/, "")
        .split(":")
        .at(-1)
        .replace(/^refs\/heads\//, "") ?? "HEAD",
  );
  return { directory, branches: branches.length > 0 ? branches : ["HEAD"] };
}

/** The PRs that a shell command opens or pushes to, each with its repo's root, its base and its body. */
function pullRequests() {
  const found = [];
  let directory = cwd;
  for (const call of programsIn(tool_input.command)) {
    if (call.program === "cd") directory = resolve(directory, call.args[0] ?? ".");
    const opened = pullRequestCall(call);
    const pushed = pushCall(call);
    if (opened?.action !== "create" && !pushed) continue;
    const root = git(resolve(directory, pushed?.directory ?? "."), "rev-parse", "--show-toplevel");
    // A repo with no gate, or a branch cut before it, has nothing to read.
    if (!root || !existsSync(join(root, GATE))) continue;
    if (opened) {
      if (isAnotherRepo(root, opened.repo)) continue;
      const file = opened.bodyFile && resolve(directory, opened.bodyFile);
      const body = file && existsSync(file) ? readFileSync(file, "utf8") : "";
      found.push({ root, base: opened.base ?? "dev", body });
      continue;
    }
    for (const name of pushed.branches) {
      const branch = name === "HEAD" ? git(root, "branch", "--show-current") : name;
      if (!branch) continue;
      const fields = ["--state", "open", "--json", "baseRefName,body"];
      const open = read(root, "gh", "pr", "list", "--head", branch, ...fields);
      for (const { baseRefName, body } of JSON.parse(open ?? "[]")) {
        found.push({ root, base: baseRefName, body });
      }
    }
  }
  return found;
}

/** What the block message says about one red job. */
function describe(root, jobs, { state, workflow, job, url, start, runningUrl }) {
  const lines = [
    `- ${workflow} / ${job} ${state === "failure" ? "failed on dev" : "stopped on dev with no result"}: ${url}`,
  ];
  if (runningUrl) {
    lines.push(`  A newer run still goes, and counts only once it passes: ${runningUrl}`);
  }
  const since = ["--state", "merged", "--search", `merged:>=${start}`, "--json", "url,title"];
  const merged = JSON.parse(read(root, "gh", "pr", "list", "--base", "dev", ...since) ?? "[]");
  if (merged.length > 0) {
    lines.push("  PRs merged into dev since that run started:");
    lines.push(...merged.map((pr) => `    ${pr.url} ${pr.title}`));
  }
  const { localCheck } = jobs.find((entry) => entry.workflow === workflow && entry.job === job);
  lines.push(
    localCheck
      ? `  Locally, \`${localCheck}\` runs the same check.`
      : "  The job has no local check; the PR's CI runs it.",
  );
  return lines.join("\n");
}

const red = new Set();
for (const { root, base, body } of pullRequests()) {
  const { releaseBranch, jobs } = JSON.parse(readFileSync(join(root, LIST), "utf8"));
  if (base !== "dev" && base !== releaseBranch) continue;
  for (const line of (read(root, join(root, GATE)) ?? "").split("\n").filter(Boolean)) {
    const [state, workflow, job, url, start, runningUrl] = line.split("\t");
    if (state === "unknown") {
      notices.push(`${workflow} / ${job} has no result on dev that could be read.`);
      continue;
    }
    // The command holds the text of `--body`. The URL ends at a character that is no digit, so run 123 is not found inside run 1234.
    if (new RegExp(`${RegExp.escape(url)}(?!\\d)`).test(`${body}\n${tool_input.command}`)) continue;
    red.add(describe(root, jobs, { state, workflow, job, url, start, runningUrl }));
  }
}

if (red.size > 0) {
  console.error(
    `An after-merge job is red on dev, so fix it before this command:\n${[...red].join("\n")}\nPut the fix on this branch, in a commit of its own with the prefix its change takes (\`fix:\`, \`test:\`, \`ci:\`); for a release PR, in a PR into dev. Then put each run URL above into the PR body, as text of \`--body\` or in the file of \`--body-file\`, with the link of the merged PR that fixed it if one did; the hook then lets the command through.`,
  );
  process.exit(2);
}
if (notices.length > 0) {
  const systemMessage = `block-pr-while-dev-jobs-fail.mjs let this command through without a full answer on the after-merge jobs. The PR's CI runs each job that has no result on dev. ${[...new Set(notices)].join(" ")}`;
  console.log(JSON.stringify({ systemMessage }));
}
