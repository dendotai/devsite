import { spawnSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { describe, expect, test } from "vitest";
import { parse } from "yaml";
import { runProgram, writeProgram } from "../tests/programs.mjs";

const ROOT = join(import.meta.dirname, "../..");
const GATE_DIR = ".github/actions/choose-jobs";
const LIST_PATH = "checks/ci/after-merge-jobs.json";
const HOOK = ".claude/hooks/block-pr-while-dev-jobs-fail.mjs";
const readJson = (path) => JSON.parse(readFileSync(join(ROOT, path), "utf8"));
const REAL_LIST = readJson(LIST_PATH);

// Answers each `gh` call from a JSON file in $FAKE_GH, and applies `--jq` as `gh` does. A missing file is a failed call.
const FAKE_GH = `#!/bin/bash
args=("$@")
value() { for i in "\${!args[@]}"; do [ "\${args[$i]}" = "$1" ] && echo "\${args[$((i + 1))]}"; done; }
case "$1 $2" in
  "run list")
    if [ -n "$(value --commit)" ]; then key=commit-runs; else key=runs; fi ;;
  "pr list")
    if [ -n "$(value --head)" ]; then key="open-prs-$(value --head)"; else key=merged-prs; fi ;;
  api*)
    case "$2" in
      */actions/runs/*/jobs*) key=jobs-$(sed -E 's|.*/runs/([0-9]+)/jobs.*|\\1|' <<<"$2") ;;
      */pulls/*/files*) key=files ;;
      */git/commits/*) key=commit-\${2##*/} ;;
    esac ;;
esac
file="$FAKE_GH/$key.json"
[ -f "$file" ] || { echo "fake gh: no $key.json" >&2; exit 1; }
filter=$(value --jq)
if [ -n "$filter" ]; then jq -r "$filter" "$file"; else cat "$file"; fi
`;

const LIST = {
  releaseBranch: "main",
  jobs: [
    {
      workflow: "slow.yml",
      job: "e2e",
      category: "every-merge",
      runOnPrWhenChanged: ["pins/*"],
      localCheck: "bun run e2e",
    },
    { workflow: "slow.yml", job: "scan", category: "every-merge", promotionRun: true },
    { workflow: "slow.yml", job: "webkit", category: "promotion" },
  ],
};
const NO_RELEASE_BRANCH = { ...LIST, releaseBranch: null };

const runUrl = (id) => `https://github.com/ada/project/actions/runs/${id}`;
const writeJson = (path, value) => writeFileSync(path, JSON.stringify(value));

/** The gate finds the list of its repo by its own path, so each test's repo has the files. */
function copyGate(directory) {
  mkdirSync(directory, { recursive: true });
  for (const file of readdirSync(join(ROOT, GATE_DIR))) {
    writeProgram(join(directory, file), readFileSync(join(ROOT, GATE_DIR, file)));
  }
}

/** A git repo with the gate and the list, and a fake `gh` on `PATH` that answers from `files`. With no `runs`, `gh` cannot read them. */
function setup({ runs, files = {}, list = LIST, project = "." }) {
  const dir = mkdtempSync(join(tmpdir(), "after-merge-gate-"));
  const repo = join(dir, "repo");
  const fake = join(dir, "fake");
  const bin = join(dir, "bin");
  for (const path of [join(repo, project, dirname(LIST_PATH)), fake, bin]) {
    mkdirSync(path, { recursive: true });
  }
  copyGate(join(repo, project, GATE_DIR));
  writeJson(join(repo, project, LIST_PATH), list);
  spawnSync("git", ["init", "--quiet", "--initial-branch", "feature"], { cwd: repo });
  spawnSync("git", ["remote", "add", "origin", "git@github.com:ada/project.git"], { cwd: repo });
  writeProgram(join(bin, "gh"), FAKE_GH);

  if (runs) {
    writeJson(
      join(fake, "runs.json"),
      runs.map(({ id, status = "completed", event = "push" }) => ({
        databaseId: id,
        status,
        event,
        url: runUrl(id),
        createdAt: `2026-12-0${id}T10:00:00Z`,
      })),
    );
  }
  for (const { id, jobs = {} } of runs ?? []) {
    const listed = Object.entries(jobs).map(([name, conclusion]) => ({ name, conclusion }));
    writeJson(join(fake, `jobs-${id}.json`), { jobs: listed });
  }
  for (const [key, value] of Object.entries(files)) writeJson(join(fake, `${key}.json`), value);
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, FAKE_GH: fake };
  return { dir, repo, env };
}

const passed = { e2e: "success", scan: "success", webkit: "success" };
const GREEN = [{ id: 1, jobs: passed }];

async function getFailed(options) {
  const { repo, env } = setup(options);
  const script = join(repo, GATE_DIR, "get-failed-dev-jobs.sh");
  const { stdout, stderr } = await runProgram(script, [], { env });
  expect(stderr).toBe("");
  const lines = stdout.split("\n").filter(Boolean);
  return lines.map((line) => line.split("\t"));
}
const stateAndJob = ([state, , job]) => [state, job];

describe.concurrent("get-failed-dev-jobs.sh", () => {
  test("prints nothing for a job whose last finished run on dev passed", async () => {
    expect(await getFailed({ runs: GREEN })).toEqual([]);
  });

  test("prints a job whose last finished run failed, with a newer run that still goes", async () => {
    const runs = [
      { id: 3, status: "in_progress" },
      { id: 2, jobs: { ...passed, e2e: "failure" } },
    ];
    expect(await getFailed({ runs })).toEqual([
      ["failure", "slow.yml", "e2e", runUrl(2), "2026-12-02T10:00:00Z", runUrl(3)],
    ]);
  });

  test("judges each job on its own, not on the run's result", async () => {
    const runs = [
      { id: 2, jobs: { ...passed, scan: "failure" } },
      { id: 1, jobs: { ...passed, e2e: "failure" } },
    ];
    expect((await getFailed({ runs })).map(stateAndJob)).toEqual([["failure", "scan"]]);
  });

  test("a job that a failed gate skipped counts as failed, not as the older pass", async () => {
    const skipped = { "choose-jobs": "failure", e2e: "skipped", scan: "skipped" };
    const lines = await getFailed({ runs: [{ id: 2, jobs: skipped }, ...GREEN] });
    expect(lines.map((line) => [line[0], line[2], line[3]])).toEqual([
      ["failure", "e2e", runUrl(2)],
      ["failure", "scan", runUrl(2)],
    ]);
  });

  test("a job that a passed gate skipped says nothing, so the run before it decides", async () => {
    const skipped = { ...passed, "choose-jobs": "success", scan: "skipped" };
    expect(await getFailed({ runs: [{ id: 2, jobs: skipped }, ...GREEN] })).toEqual([]);
    expect((await getFailed({ runs: [{ id: 2, jobs: skipped }] })).map(stateAndJob)).toEqual([
      ["unknown", "scan"],
    ]);
  });

  test("a run that a newer merge stopped says nothing, so the run before it decides", async () => {
    const failed = { id: 1, jobs: { e2e: "failure", scan: "failure" } };
    const stopped = { id: 2, jobs: { e2e: "cancelled", scan: "cancelled" } };
    expect(await getFailed({ runs: [{ id: 3, jobs: passed }, stopped, failed] })).toEqual([]);
    const waiting = { id: 3, status: "queued" };
    expect((await getFailed({ runs: [waiting, stopped, failed] })).map(stateAndJob)).toEqual([
      ["failure", "e2e"],
      ["failure", "scan"],
    ]);
  });

  test("prints a job whose newest run stopped with no result", async () => {
    const runs = [{ id: 2, jobs: { ...passed, e2e: "cancelled" } }, ...GREEN];
    expect((await getFailed({ runs })).map(stateAndJob)).toEqual([["stopped", "e2e"]]);
  });

  test("leaves out a PR's run, such as the release PR from dev", async () => {
    const failed = { e2e: "failure", scan: "failure" };
    const runs = [{ id: 2, event: "pull_request", jobs: failed }, ...GREEN];
    expect(await getFailed({ runs })).toEqual([]);
  });

  test("prints a job as unknown when dev has no finished run of it, or `gh` fails", async () => {
    expect(
      (await getFailed({ runs: [{ id: 1, jobs: { e2e: "success" } }] })).map(stateAndJob),
    ).toEqual([["unknown", "scan"]]);
    expect((await getFailed({})).map(stateAndJob)).toEqual([
      ["unknown", "e2e"],
      ["unknown", "scan"],
    ]);
  });

  test("reads the promotion jobs too when there is no release branch", async () => {
    const runs = [{ id: 1, jobs: { ...passed, webkit: "failure" } }];
    expect(await getFailed({ runs })).toEqual([]);
    expect((await getFailed({ runs, list: NO_RELEASE_BRANCH })).map(stateAndJob)).toEqual([
      ["failure", "webkit"],
    ]);
  });
});

/** Runs the gate as the action does, with its files outside the checkout, where GitHub can put them. */
async function runGate(facts, { workflow = "slow.yml", project = ".", ...options }) {
  const { dir, repo, env } = setup({ project, ...options });
  const action = join(dir, "action");
  copyGate(action);
  const output = join(dir, "output");
  writeFileSync(output, "");
  const { status, stdout, stderr } = await runProgram(join(action, "choose-jobs.sh"), [workflow], {
    cwd: repo,
    env: {
      ...env,
      GITHUB_WORKSPACE: repo,
      GITHUB_OUTPUT: output,
      PROJECT_DIR: project,
      BRANCH: "",
      BASE: "",
      PR: "7",
      MERGE_SHA: "merge",
      HEAD_SHA: "head",
      ...facts,
    },
  });
  const lines = readFileSync(output, "utf8").split("\n").filter(Boolean);
  const outputs = Object.fromEntries(lines.map((line) => line.split("=")));
  return { status, stderr, notices: stdout, outputs };
}

async function choose(facts, options) {
  const { status, stderr, notices, outputs } = await runGate(facts, options);
  expect({ status, stderr }).toEqual({ status: 0, stderr: "" });
  return {
    prJobs: outputs["pr-jobs"],
    jobs: JSON.parse(outputs["after-merge-jobs"]),
    tests: outputs.tests,
    notices,
  };
}

const PUSH = { EVENT: "push", BRANCH: "dev" };
const PR_INTO_DEV = { EVENT: "pull_request", BASE: "dev" };
const PR_INTO_MAIN = { EVENT: "pull_request", BASE: "main" };
const changes = (...names) => ({ files: names.map((filename) => ({ filename })) });
const trees = (merge, head, run) => ({
  "commit-merge": { tree: { sha: merge } },
  "commit-head": { tree: { sha: head } },
  "commit-runs": run ? [{ url: runUrl(5), ...run }] : [],
});
const PASSED_RUN = { status: "completed", conclusion: "success" };

describe.concurrent("choose-jobs.sh", () => {
  test("the push to dev runs the every-merge jobs only", async () => {
    expect(await choose(PUSH, {})).toMatchObject({
      prJobs: "false",
      jobs: ["e2e", "scan"],
      tests: "every-merge",
    });
  });

  test.each([
    { EVENT: "schedule" },
    { EVENT: "workflow_dispatch" },
    { EVENT: "push", BRANCH: "main" },
  ])("%o runs every job and every test", async (facts) => {
    expect(await choose(facts, {})).toMatchObject({
      prJobs: "true",
      jobs: ["e2e", "scan", "webkit"],
      tests: "all",
    });
  });

  test("a PR into dev runs no listed job while dev is green", async () => {
    const files = changes("src/a.ts");
    expect(await choose(PR_INTO_DEV, { runs: GREEN, files })).toMatchObject({
      prJobs: "true",
      jobs: [],
    });
  });

  test("a PR into dev runs a job that is not green on dev, and says why", async () => {
    const files = changes("src/a.ts");
    const runs = [{ id: 2, jobs: { e2e: "cancelled", scan: "failure" } }];
    const { jobs, tests, notices } = await choose(PR_INTO_DEV, { runs, files });
    expect({ jobs, tests }).toEqual({ jobs: ["e2e", "scan"], tests: "every-merge" });
    expect(notices).toContain(
      `scan runs in this PR because its last run on dev failed: ${runUrl(2)}`,
    );
    expect(notices).toContain("e2e runs in this PR because its newest run on dev stopped");
    expect((await choose(PR_INTO_DEV, { files })).notices).toContain(
      "dev has no finished run of it",
    );
  });

  test("a PR into dev runs a job when it changes a path the job's runOnPrWhenChanged names", async () => {
    const files = changes("src/a.ts", "pins/deep/VERSION");
    expect((await choose(PR_INTO_DEV, { runs: GREEN, files })).jobs).toEqual(["e2e"]);
  });

  test("a project in a subdirectory has its list and its changed paths there", async () => {
    const options = { runs: GREEN, project: "template" };
    const inside = changes("template/pins/VERSION");
    expect((await choose(PR_INTO_DEV, { ...options, files: inside })).jobs).toEqual(["e2e"]);
    const outside = changes("pins/VERSION");
    expect((await choose(PR_INTO_DEV, { ...options, files: outside })).jobs).toEqual([]);
  });

  test("a PR into main runs only the promotion jobs and tests when the run on dev tested the same files", async () => {
    for (const run of [PASSED_RUN, { status: "in_progress", conclusion: "" }]) {
      expect(await choose(PR_INTO_MAIN, { files: trees("a", "a", run) })).toMatchObject({
        prJobs: "true",
        jobs: ["scan", "webkit"],
        tests: "promotion",
      });
    }
  });

  test.each([
    ["its merge changes files", trees("a", "b", PASSED_RUN)],
    ["the run on dev failed", trees("a", "a", { status: "completed", conclusion: "failure" })],
    ["dev has no run on its head", trees("a", "a")],
  ])("a PR into main runs every job and test when %s", async (_, files) => {
    expect(await choose(PR_INTO_MAIN, { files })).toMatchObject({
      prJobs: "true",
      jobs: ["e2e", "scan", "webkit"],
      tests: "all",
    });
  });

  test("with no release branch, the push to dev runs every listed job and test", async () => {
    expect(await choose(PUSH, { list: NO_RELEASE_BRANCH })).toMatchObject({
      prJobs: "false",
      jobs: ["e2e", "scan", "webkit"],
      tests: "all",
    });
  });

  test("with no release branch, a PR runs a promotion job that is red on dev, with every test", async () => {
    const runs = [{ id: 2, jobs: { ...passed, webkit: "failure" } }];
    const files = changes("src/a.ts");
    for (const facts of [PR_INTO_DEV, PR_INTO_MAIN]) {
      expect(await choose(facts, { runs, files, list: NO_RELEASE_BRANCH })).toMatchObject({
        jobs: ["webkit"],
        tests: "all",
      });
    }
  });

  test("fails when it cannot read the PR's files or the list, so the PR shows a red gate", async () => {
    const { status, stderr } = await runGate(PR_INTO_DEV, { runs: GREEN });
    expect({ status, stderr }).toEqual({ status: 1, stderr: "fake gh: no files.json\n" });
    expect((await runGate({ ...PUSH, PROJECT_DIR: "gone" }, {})).status).not.toBe(0);
  });
});

describe.concurrent("the listed jobs of this repo", () => {
  const chosen = async (workflow, facts, options = {}) =>
    (await choose(facts, { ...options, workflow, list: REAL_LIST })).jobs.toSorted();
  const green = { devsite: "success", install: "success" };

  test.each([
    ["e2e.yml", ["devsite", "install"]],
    ["ci.yml", ["analyze-swift"]],
    ["codeql.yml", ["codeql-swift"]],
  ])(
    "the push to dev, and a PR into main that dev did not test, run those of %s",
    async (workflow, jobs) => {
      expect(await chosen(workflow, PUSH)).toEqual(jobs);
      expect(await chosen(workflow, PR_INTO_MAIN, { files: trees("a", "b", PASSED_RUN) })).toEqual(
        jobs,
      );
      expect(await chosen(workflow, PR_INTO_MAIN, { files: trees("a", "a", PASSED_RUN) })).toEqual(
        [],
      );
    },
  );

  test("a PR into dev runs the one that is red there, or whose files it changes", async () => {
    const files = changes("tools.toml");
    const e2e = (install) => ({ runs: [{ id: 2, jobs: { ...green, install } }], files });
    expect(await chosen("e2e.yml", PR_INTO_DEV, e2e("success"))).toEqual([]);
    expect(await chosen("e2e.yml", PR_INTO_DEV, e2e("failure"))).toEqual(["install"]);
    const swift = { runs: [{ id: 2, jobs: { "analyze-swift": "success" } }] };
    expect(await chosen("ci.yml", PR_INTO_DEV, { ...swift, files })).toEqual(["analyze-swift"]);
    expect(await chosen("ci.yml", PR_INTO_DEV, { ...swift, files: changes("README.md") })).toEqual(
      [],
    );
  });
});

const RED = [
  { id: 3, status: "in_progress" },
  { id: 2, jobs: { ...passed, e2e: "failure" } },
];
const MERGED = [{ url: "https://github.com/ada/project/pull/9", title: "Merged" }];
const openPr = (body, baseRefName = "dev") => ({ "open-prs-feature": [{ baseRefName, body }] });

/** Runs the hook in a repo where the job `e2e` is red on dev and `feature` has no open PR. `change` alters that repo and returns more environment variables. */
function runHook(command, { files, bodyFile, change, subdirectory = ".", ...options } = {}) {
  const { dir, repo, env } = setup({
    runs: RED,
    files: { "merged-prs": MERGED, "open-prs-feature": [], ...files },
    ...options,
  });
  if (bodyFile) writeFileSync(join(repo, "body.md"), bodyFile);
  return runProgram(process.execPath, [join(ROOT, HOOK)], {
    env: { ...env, ...change?.(dir) },
    input: JSON.stringify({
      tool_input: { command: command.replaceAll("<repo>", repo) },
      cwd: join(repo, subdirectory),
    }),
  });
}
const PASSED = { status: 0, stdout: "", stderr: "" };
function noticeOf({ status, stdout }) {
  expect(status).toBe(0);
  return JSON.parse(stdout).systemMessage;
}

describe.concurrent("block-pr-while-dev-jobs-fail.mjs", () => {
  test("blocks `gh pr create` while a job is red, and names the run, the newer run, the merged PRs and the local check", async () => {
    const { status, stderr } = await runHook('gh pr create --title "feat: x" --body "Closes #1"');
    expect(status).toBe(2);
    expect(stderr).toContain(`slow.yml / e2e failed on dev: ${runUrl(2)}`);
    expect(stderr).toContain(runUrl(3));
    expect(stderr).toContain("https://github.com/ada/project/pull/9 Merged");
    expect(stderr).toContain("`bun run e2e`");
  });

  test("names a stopped job with no local check", async () => {
    const runs = [{ id: 2, jobs: { ...passed, scan: "cancelled" } }];
    const { status, stderr } = await runHook("gh pr create", { runs, files: { "merged-prs": [] } });
    expect(status).toBe(2);
    expect(stderr).toContain(`slow.yml / scan stopped on dev with no result: ${runUrl(2)}`);
    expect(stderr).toContain("The job has no local check");
    expect(stderr).not.toContain("PRs merged into dev since");
  });

  test("still blocks when `gh` cannot list the merged PRs", async () => {
    const change = (dir) => rmSync(join(dir, "fake/merged-prs.json"));
    expect((await runHook("gh pr create", { change })).status).toBe(2);
  });

  test("lets the PR through when its body holds the failed run's URL", async () => {
    expect(await runHook(`gh pr create --body "Fixes ${runUrl(2)}"`)).toMatchObject(PASSED);
    const heredoc = `gh pr create --body "$(cat <<'EOF'\nFixes ${runUrl(2)}.\nEOF\n)"`;
    expect(await runHook(heredoc)).toMatchObject(PASSED);
    for (const flag of ["--body-file body.md", "-F <repo>/body.md"]) {
      const bodyFile = `Fixes ${runUrl(2)}`;
      expect(await runHook(`gh pr create ${flag}`, { bodyFile })).toMatchObject(PASSED);
    }
  });

  test("a body that names another run whose number starts the same way does not count", async () => {
    expect((await runHook(`gh pr create --body "Fixes ${runUrl(2)}5"`)).status).toBe(2);
  });

  test("a body file that does not exist holds no URL", async () => {
    expect((await runHook("gh pr create --body-file gone.md")).status).toBe(2);
  });

  test.each([
    "gh pr create --base main",
    "gh pr create -R ada/project",
    "gh pr create --repo https://github.com/ada/project",
    "cd <repo> && gh pr create",
    "git push; gh pr create",
  ])("blocks `%s`", async (command) => {
    expect((await runHook(command)).status).toBe(2);
  });

  test.each([
    "git status",
    "cd",
    "gh pr edit 7 --title x",
    "gh pr create --base feature-x",
    "gh pr create -R grace/tool",
    "cd / && gh pr create",
    "echo git push",
    "git",
  ])("lets `%s` through", async (command) => {
    expect(await runHook(command, { files: openPr("") })).toMatchObject(PASSED);
  });

  test.each([
    "git push",
    "git push --force-with-lease",
    "git push -u origin feature",
    "git push origin HEAD",
    "git push origin +local:refs/heads/feature",
    'git push origin "$(git branch --show-current)"',
    "git push $REMOTE",
    "git -C <repo> push",
    "git -C .. push",
    "git -c push.default=current push -o ci.skip origin",
    "cd .. && git push",
    "bun run lint && git push",
  ])("blocks `%s` to a branch whose open PR lacks the run's URL", async (command) => {
    const options = { files: openPr("Closes #1"), subdirectory: "checks" };
    expect((await runHook(command, options)).status).toBe(2);
  });

  test("lets a push through when the PR names the run, goes into another branch, or does not exist", async () => {
    expect(await runHook("git push", { files: openPr(`Fixes ${runUrl(2)}`) })).toMatchObject(
      PASSED,
    );
    expect(await runHook("git push", { files: openPr("", "feature-x") })).toMatchObject(PASSED);
    expect(await runHook("git push")).toMatchObject(PASSED);
    const files = { ...openPr(""), "open-prs-other": [] };
    expect(await runHook("git push origin other", { files })).toMatchObject(PASSED);
  });

  test("lets a push from no branch through", async () => {
    const change = (dir) => writeFileSync(join(dir, "repo/.git/HEAD"), `${"a".repeat(40)}\n`);
    expect(await runHook("git push", { files: openPr(""), change })).toMatchObject(PASSED);
  });

  test("lets the command through in a repo with no gate, or with no git", async () => {
    const change = (dir) => rmSync(join(dir, "repo", GATE_DIR), { recursive: true });
    expect(await runHook("gh pr create", { change })).toMatchObject(PASSED);
    const noPrograms = () => ({ PATH: "/nowhere" });
    expect(await runHook("gh pr create", { change: noPrograms })).toMatchObject(PASSED);
  });

  test("lets the command through with a notice when `gh` cannot read the runs", async () => {
    const notice = noticeOf(await runHook("gh pr create", { runs: undefined, files: {} }));
    expect(notice).toContain("slow.yml / e2e has no result on dev that could be read");
  });

  test("lets a push through with a notice when `gh` cannot read the open PRs, or is missing", async () => {
    expect(noticeOf(await runHook("git push origin other"))).toContain("no open-prs-other.json");
    const change = (dir) => {
      const git = spawnSync("which", ["git"], { encoding: "utf8" }).stdout.trim();
      mkdirSync(join(dir, "only-git"));
      symlinkSync(git, join(dir, "only-git/git"));
      return { PATH: join(dir, "only-git") };
    };
    expect(noticeOf(await runHook("git push", { change }))).toContain("ENOENT");
  });

  test("lets the command through with a notice when the gate's script fails", async () => {
    const change = (dir) =>
      writeProgram(join(dir, "repo", GATE_DIR, "get-failed-dev-jobs.sh"), "#!/bin/sh\nexit 1\n");
    expect(noticeOf(await runHook("gh pr create", { change }))).toContain("failed");
  });
});

// The list and the workflows must agree, or a listed job runs on every PR, or never after the merge.
describe("after-merge-jobs.json", () => {
  test("names the release branch, or `null`", () => {
    expect(REAL_LIST).toHaveProperty("releaseBranch");
  });

  test("each entry has only known fields and a known category", () => {
    const fields = "workflow job category promotionRun runOnPrWhenChanged localCheck".split(" ");
    for (const entry of REAL_LIST.jobs) {
      expect(fields).toEqual(expect.arrayContaining(Object.keys(entry)));
      expect(["every-merge", "promotion"]).toContain(entry.category);
    }
  });

  describe.each([...new Set(REAL_LIST.jobs.map(({ workflow }) => workflow))])("%s", (file) => {
    const { on, jobs } = parse(readFileSync(join(ROOT, ".github/workflows", file), "utf8"));
    const entries = REAL_LIST.jobs.filter(({ workflow }) => workflow === file);
    const listed = entries.map(({ job }) => job);

    test("runs on the push to dev and on PRs", () => {
      expect(on.push?.branches).toContain("dev");
      expect(Object.keys(on)).toContain("pull_request");
    });

    test("has the gate, named after this workflow", () => {
      const steps = jobs["choose-jobs"]?.steps ?? [];
      const gate = steps.find(({ uses }) => uses?.endsWith(`/${GATE_DIR}`));
      expect(gate?.with?.workflow).toBe(file);
    });

    test("each listed job exists, has no `name`, and runs only when the gate names it", () => {
      for (const job of listed) {
        expect(jobs[job]).toBeDefined();
        expect(jobs[job].name).toBeUndefined();
        expect(jobs[job].if).toContain(
          `contains(fromJSON(needs.choose-jobs.outputs.after-merge-jobs), '${job}')`,
        );
      }
    });

    test("each job with `promotionRun` reads which tests to run", () => {
      for (const { job } of entries.filter(({ promotionRun }) => promotionRun)) {
        expect(JSON.stringify(jobs[job].steps)).toContain("needs.choose-jobs.outputs.tests");
      }
    });

    test("every other job runs only when the gate runs the PR jobs", () => {
      for (const [name, job] of Object.entries(jobs)) {
        if (name === "choose-jobs" || listed.includes(name)) continue;
        expect(job.if ?? "").toContain("needs.choose-jobs.outputs.pr-jobs == 'true'");
      }
    });
  });

  test("each localCheck names a script that exists", () => {
    for (const { localCheck } of REAL_LIST.jobs) {
      if (!localCheck) continue;
      const [, directory = ".", script] =
        localCheck.match(/^bun run (?:--cwd (\S+) )?(\S+)$/) ?? [];
      if (script)
        expect(Object.keys(readJson(join(directory, "package.json")).scripts)).toContain(script);
      else expect(spawnSync("test", ["-x", join(ROOT, localCheck)]).status).toBe(0);
    }
  });

  test("`.claude/settings.json` runs the hook before each Bash call", () => {
    const { hooks } = readJson(".claude/settings.json");
    const commands = hooks.PreToolUse.filter(({ matcher }) => matcher === "Bash").flatMap((entry) =>
      entry.hooks.map(({ command }) => command),
    );
    expect(commands).toContain(`bun "$CLAUDE_PROJECT_DIR"/${HOOK}`);
  });
});
