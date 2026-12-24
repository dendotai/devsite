import { spawnSync } from "node:child_process";
import {
  chmodSync,
  copyFileSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterAll, describe, expect, test } from "vitest";
import { parse } from "yaml";

const ROOT = join(import.meta.dirname, "..");
const GATE_DIR = ".github/actions/choose-jobs";
const LIST_PATH = "checks/ci/after-merge-jobs.json";

// Answers each `gh` call the scripts make from a JSON file in $FAKE_GH, and applies `--jq` as `gh` does. A missing file is a failed call.
const FAKE_GH = `#!/bin/bash
args=("$@")
jq_filter=""
for i in "\${!args[@]}"; do
  [ "\${args[$i]}" = --jq ] && jq_filter=\${args[$((i + 1))]}
done
value() { for i in "\${!args[@]}"; do [ "\${args[$i]}" = "$1" ] && echo "\${args[$((i + 1))]}"; done; }
case "$1 $2" in
  "run list")
    if [ -n "$(value --commit)" ]; then key="commit-runs-$(value --workflow)"; else key="runs-$(value --workflow)"; fi ;;
  "pr view") key=pr-view ;;
  "pr list") key=pr-list ;;
  api*)
    case "$2" in
      */actions/runs/*/jobs*) key=jobs-$(sed -E 's|.*/runs/([0-9]+)/jobs.*|\\1|' <<<"$2") ;;
      */pulls/*/files*) key=files ;;
      */git/commits/*) key=commit-\${2##*/} ;;
    esac ;;
esac
file="$FAKE_GH/$key.json"
[ -f "$file" ] || { echo "fake gh: no $key.json" >&2; exit 1; }
if [ -n "$jq_filter" ]; then jq -r "$jq_filter" "$file"; else cat "$file"; fi
`;

const LIST = {
  jobs: [
    {
      workflow: "slow.yml",
      job: "e2e",
      category: "every-merge",
      runOnPrWhenChanged: ["pins/*"],
      localCheck: "bun run e2e",
    },
    { workflow: "slow.yml", job: "scan", category: "every-merge", runOnPrWhenChanged: [] },
    { workflow: "slow.yml", job: "webkit", category: "promotion", runOnPrWhenChanged: [] },
  ],
};

type Run = { id: number; status?: string; event?: string; jobs?: Record<string, string> };
const runUrl = (id: number) => `https://github.com/o/r/actions/runs/${id}`;

const tempDirs: string[] = [];
afterAll(() => {
  for (const dir of tempDirs) rmSync(dir, { recursive: true });
});

// A git repo with the gate's scripts and the list above, and a fake `gh` on PATH that answers from `files`.
const setup = (runs: Run[] | null, files: Record<string, unknown> = {}) => {
  const dir = mkdtempSync(join(tmpdir(), "after-merge-gate-"));
  tempDirs.push(dir);
  const repo = join(dir, "repo");
  const fake = join(dir, "fake");
  const bin = join(dir, "bin");
  for (const sub of [join(repo, GATE_DIR), join(repo, "checks/ci"), fake, bin]) {
    mkdirSync(sub, { recursive: true });
  }
  for (const script of [
    "get-failed-dev-jobs.sh",
    "choose-jobs.sh",
    "block-pr-while-dev-jobs-fail.sh",
  ]) {
    copyFileSync(join(ROOT, GATE_DIR, script), join(repo, GATE_DIR, script));
    chmodSync(join(repo, GATE_DIR, script), 0o755);
  }
  writeFileSync(join(repo, LIST_PATH), JSON.stringify(LIST));
  spawnSync("git", ["init", "--quiet", "--initial-branch", "feature"], { cwd: repo });
  writeFileSync(join(bin, "gh"), FAKE_GH);
  chmodSync(join(bin, "gh"), 0o755);

  if (runs) {
    const listed = runs.map((run) => ({
      databaseId: run.id,
      status: run.status ?? "completed",
      conclusion: "",
      event: run.event ?? "push",
      url: runUrl(run.id),
      createdAt: `2026-12-0${run.id % 9}T10:00:00Z`,
    }));
    writeFileSync(join(fake, "runs-slow.yml.json"), JSON.stringify(listed));
    for (const run of runs) {
      const jobs = Object.entries(run.jobs ?? {}).map(([name, conclusion]) => ({
        name,
        conclusion,
      }));
      writeFileSync(join(fake, `jobs-${run.id}.json`), JSON.stringify({ jobs }));
    }
  }
  for (const [key, value] of Object.entries(files)) {
    writeFileSync(join(fake, `${key}.json`), JSON.stringify(value));
  }
  const env = { ...process.env, PATH: `${bin}:${process.env.PATH}`, FAKE_GH: fake };
  return { dir, repo, env };
};

const getFailed = (runs: Run[] | null) => {
  const { repo, env } = setup(runs);
  const result = spawnSync(join(repo, GATE_DIR, "get-failed-dev-jobs.sh"), [], {
    env,
    encoding: "utf8",
  });
  expect(result.stderr).toBe("");
  return result.stdout
    .split("\n")
    .filter(Boolean)
    .map((line) => line.split("\t"));
};

describe("get-failed-dev-jobs.sh", () => {
  test("prints nothing for a job whose last finished run on dev passed", () => {
    expect(getFailed([{ id: 2, jobs: { e2e: "success", scan: "success" } }])).toEqual([]);
  });

  test("a job that a failed gate skipped on dev counts as failed, not as the older pass", () => {
    const lines = getFailed([
      { id: 2, jobs: { "choose-jobs": "failure", e2e: "skipped", scan: "skipped" } },
      { id: 1, jobs: { e2e: "success", scan: "success" } },
    ]);
    expect(lines.map((line) => [line[0], line[2], line[3]])).toEqual([
      ["failure", "e2e", runUrl(2)],
      ["failure", "scan", runUrl(2)],
    ]);
  });

  test("prints a job whose last finished run failed, with a newer run that still goes", () => {
    const lines = getFailed([
      { id: 3, status: "in_progress" },
      { id: 2, jobs: { e2e: "failure", scan: "success" } },
    ]);
    expect(lines).toEqual([
      ["failure", "slow.yml", "e2e", runUrl(2), "2026-12-02T10:00:00Z", runUrl(3)],
    ]);
  });

  test("judges each job on its own, not on the run's result", () => {
    const lines = getFailed([
      { id: 2, jobs: { e2e: "success", scan: "failure" } },
      { id: 1, jobs: { e2e: "failure", scan: "success" } },
    ]);
    expect(lines.map((line) => line[2])).toEqual(["scan"]);
  });

  test("a run that a newer merge stopped says nothing, so the run before it decides", () => {
    const lines = getFailed([
      { id: 3, jobs: { e2e: "success", scan: "success" } },
      { id: 2, jobs: { e2e: "cancelled", scan: "cancelled" } },
      { id: 1, jobs: { e2e: "failure", scan: "failure" } },
    ]);
    expect(lines).toEqual([]);
  });

  test("prints a job whose newest run stopped with no result", () => {
    const lines = getFailed([
      { id: 2, jobs: { e2e: "cancelled", scan: "success" } },
      { id: 1, jobs: { e2e: "success", scan: "success" } },
    ]);
    expect(lines.map((line) => [line[0], line[2]])).toEqual([["stopped", "e2e"]]);
  });

  test("leaves out a PR's run, such as the release PR from dev", () => {
    const lines = getFailed([
      { id: 2, event: "pull_request", jobs: { e2e: "failure", scan: "failure" } },
      { id: 1, jobs: { e2e: "success", scan: "success" } },
    ]);
    expect(lines).toEqual([]);
  });

  test("prints every job as unknown when dev has no finished run of it, or `gh` fails", () => {
    expect(
      getFailed([{ id: 1, jobs: { e2e: "success" } }]).map((line) => [line[0], line[2]]),
    ).toEqual([["unknown", "scan"]]);
    expect(getFailed(null).map((line) => [line[0], line[2]])).toEqual([
      ["unknown", "e2e"],
      ["unknown", "scan"],
    ]);
  });
});

const GREEN: Run[] = [{ id: 1, jobs: { e2e: "success", scan: "success" } }];

const choose = (
  facts: Record<string, string>,
  runs: Run[] | null,
  files: Record<string, unknown> = {},
) => {
  const { dir, repo, env } = setup(runs, files);
  const output = join(dir, "output");
  writeFileSync(output, "");
  const result = spawnSync(join(repo, GATE_DIR, "choose-jobs.sh"), ["slow.yml"], {
    env: {
      ...env,
      GITHUB_OUTPUT: output,
      BRANCH: "",
      BASE: "",
      PR: "7",
      MERGE_SHA: "merge",
      HEAD_SHA: "head",
      ...facts,
    },
    encoding: "utf8",
  });
  expect(result.stderr).toBe("");
  expect(result.status).toBe(0);
  const outputs = Object.fromEntries(
    readFileSync(output, "utf8")
      .split("\n")
      .filter(Boolean)
      .map((line) => line.split(/=(.*)/s).slice(0, 2)),
  );
  return {
    prJobs: outputs["pr-jobs"],
    afterMergeJobs: JSON.parse(outputs["after-merge-jobs"]),
    notices: result.stdout,
  };
};

describe("choose-jobs.sh", () => {
  test("the push to dev runs the every-merge jobs only", () => {
    expect(choose({ EVENT: "push", BRANCH: "dev" }, GREEN)).toMatchObject({
      prJobs: "false",
      afterMergeJobs: ["e2e", "scan"],
    });
  });

  test("a schedule, a run by hand, and the push to main run every job", () => {
    const runs: Record<string, string>[] = [
      { EVENT: "schedule" },
      { EVENT: "workflow_dispatch" },
      { EVENT: "push", BRANCH: "main" },
    ];
    for (const facts of runs) {
      expect(choose(facts, GREEN)).toMatchObject({
        prJobs: "true",
        afterMergeJobs: ["e2e", "scan", "webkit"],
      });
    }
  });

  test("fails when it cannot read the jobs on dev, so the PR shows a red gate, not a silent pass", () => {
    const { dir, repo, env } = setup(GREEN);
    const broken = join(dir, "broken.json");
    writeFileSync(broken, "{");
    const result = spawnSync(join(repo, GATE_DIR, "choose-jobs.sh"), ["slow.yml"], {
      env: {
        ...env,
        AFTER_MERGE_JOBS: broken,
        GITHUB_OUTPUT: join(dir, "output"),
        EVENT: "pull_request",
        BASE: "dev",
        PR: "7",
      },
    });
    expect(result.status).not.toBe(0);
  });

  test("a PR into dev runs no listed job while dev is green", () => {
    expect(
      choose({ EVENT: "pull_request", BASE: "dev" }, GREEN, { files: [{ filename: "src/a.ts" }] }),
    ).toMatchObject({
      prJobs: "true",
      afterMergeJobs: [],
    });
  });

  test("a PR into dev runs a job that is red on dev, and says why", () => {
    const result = choose(
      { EVENT: "pull_request", BASE: "dev" },
      [{ id: 2, jobs: { e2e: "success", scan: "failure" } }],
      { files: [{ filename: "src/a.ts" }] },
    );
    expect(result.afterMergeJobs).toEqual(["scan"]);
    expect(result.notices).toContain(
      `scan runs in this PR because its last run on dev failed: ${runUrl(2)}`,
    );
  });

  test("a PR into dev runs a job when it changes a path the job's runOnPrWhenChanged names", () => {
    const result = choose({ EVENT: "pull_request", BASE: "dev" }, GREEN, {
      files: [{ filename: "src/a.ts" }, { filename: "pins/deep/VERSION" }],
    });
    expect(result.afterMergeJobs).toEqual(["e2e"]);
  });

  test("a PR into main skips the every-merge jobs when the run on dev tested the same files", () => {
    const files = {
      "commit-merge": { tree: { sha: "tree" } },
      "commit-head": { tree: { sha: "tree" } },
      "commit-runs-slow.yml": [{ status: "completed", conclusion: "success", url: runUrl(5) }],
    };
    expect(choose({ EVENT: "pull_request", BASE: "main" }, GREEN, files).afterMergeJobs).toEqual([
      "webkit",
    ]);
  });

  test("a PR into main runs every job when its merge changes files the run on dev did not test", () => {
    const files = {
      "commit-merge": { tree: { sha: "tree-a" } },
      "commit-head": { tree: { sha: "tree-b" } },
      "commit-runs-slow.yml": [{ status: "completed", conclusion: "success", url: runUrl(5) }],
    };
    expect(choose({ EVENT: "pull_request", BASE: "main" }, GREEN, files).afterMergeJobs).toEqual([
      "e2e",
      "scan",
      "webkit",
    ]);
  });
});

const RED: Run[] = [
  { id: 3, status: "in_progress" },
  { id: 2, jobs: { e2e: "failure", scan: "success" } },
];

const hook = (command: string, runs: Run[] | null, files: Record<string, unknown> = {}) => {
  const { repo, env } = setup(runs, {
    "pr-list": [{ url: "https://github.com/o/r/pull/9", title: "Merged" }],
    ...files,
  });
  const input = JSON.stringify({ tool_input: { command }, cwd: repo });
  return spawnSync(join(repo, GATE_DIR, "block-pr-while-dev-jobs-fail.sh"), [], {
    env,
    input,
    encoding: "utf8",
  });
};

describe("block-pr-while-dev-jobs-fail.sh", () => {
  test("lets other commands through", () => {
    expect(hook("git status", RED).status).toBe(0);
  });

  test("blocks `gh pr create` into dev while a job is red, and names the run, the newer run, the merged PRs, and the local check", () => {
    const result = hook('gh pr create --title "feat: x" --body "Closes #1"', RED);
    expect(result.status).toBe(2);
    expect(result.stderr).toContain(`slow.yml / e2e failed on dev: ${runUrl(2)}`);
    expect(result.stderr).toContain(runUrl(3));
    expect(result.stderr).toContain("https://github.com/o/r/pull/9 Merged");
    expect(result.stderr).toContain("`bun run e2e`");
  });

  test("lets the PR through when its body holds the failed run's URL", () => {
    expect(hook(`gh pr create --body "Fixes ${runUrl(2)}"`, RED).status).toBe(0);
  });

  test("a body that names another run whose number starts the same way does not count", () => {
    expect(hook(`gh pr create --body "Fixes ${runUrl(2)}5"`, RED).status).toBe(2);
  });

  test("reads the body from `--body-file`", () => {
    const { repo, env } = setup(RED, { "pr-list": [] });
    writeFileSync(join(repo, "body.md"), `Fixes ${runUrl(2)}`);
    const input = JSON.stringify({
      tool_input: { command: "gh pr create --body-file body.md" },
      cwd: repo,
    });
    const result = spawnSync(join(repo, GATE_DIR, "block-pr-while-dev-jobs-fail.sh"), [], {
      env,
      input,
    });
    expect(result.status).toBe(0);
  });

  test("lets a PR into another branch through", () => {
    expect(hook("gh pr create --base feature-x", RED).status).toBe(0);
  });

  test("blocks `git push` to a branch whose open PR into dev lacks the run's URL", () => {
    const view = { state: "OPEN", baseRefName: "dev", body: "Closes #1" };
    expect(hook("git push", RED, { "pr-view": view }).status).toBe(2);
    expect(hook("git push", RED, { "pr-view": { ...view, body: runUrl(2) } }).status).toBe(0);
  });

  test("lets `git push` through when the branch has no open PR", () => {
    expect(hook("git push -u origin feature", RED).status).toBe(0);
  });

  test("lets the PR through with a notice when no job has a result on dev", () => {
    const result = hook("gh pr create", null);
    expect(result.status).toBe(0);
    expect(JSON.parse(result.stdout).systemMessage).toContain("slow.yml / e2e");
  });
});

// The list and the workflows must agree, or a listed job runs on every PR, or never after the merge.
describe("checks/ci/after-merge-jobs.json", () => {
  type Job = {
    name?: string;
    needs?: string | string[];
    if?: string;
    steps?: { uses?: string; with?: Record<string, string> }[];
  };
  type Workflow = { on: Record<string, { branches?: string[] } | null>; jobs: Record<string, Job> };
  const list: { jobs: { workflow: string; job: string; category: string; localCheck?: string }[] } =
    JSON.parse(readFileSync(join(ROOT, LIST_PATH), "utf8"));
  const workflow = (file: string): Workflow =>
    parse(readFileSync(join(ROOT, ".github/workflows", file), "utf8")) as Workflow;

  for (const file of [...new Set(list.jobs.map((entry) => entry.workflow))]) {
    describe(file, () => {
      const { on, jobs } = workflow(file);
      const listed = list.jobs.filter((entry) => entry.workflow === file).map((entry) => entry.job);

      test("runs on the push to dev and on PRs", () => {
        expect(on.push?.branches).toContain("dev");
        expect(Object.keys(on)).toContain("pull_request");
      });

      test("has the gate, named after this workflow", () => {
        const gate = jobs["choose-jobs"]?.steps?.find(
          (step) => step.uses === "./.github/actions/choose-jobs",
        );
        expect(gate?.with?.workflow).toBe(file);
      });

      test("each listed job exists, has no `name`, and runs only when the gate names it", () => {
        for (const job of listed) {
          expect(jobs[job]).toBeDefined();
          expect(jobs[job]?.name).toBeUndefined();
          expect(jobs[job]?.if).toContain(
            `contains(fromJSON(needs.choose-jobs.outputs.after-merge-jobs), '${job}')`,
          );
        }
      });

      test("every other job runs only when the gate runs the PR jobs", () => {
        for (const [name, job] of Object.entries(jobs)) {
          if (name === "choose-jobs" || listed.includes(name)) continue;
          expect(job.if ?? "").toContain("needs.choose-jobs.outputs.pr-jobs == 'true'");
        }
      });
    });
  }

  test("each localCheck names a command that exists", () => {
    const scripts = JSON.parse(readFileSync(join(ROOT, "package.json"), "utf8")).scripts;
    for (const { localCheck } of list.jobs) {
      if (!localCheck) continue;
      const bunScript = localCheck.match(/^bun run (\S+)$/)?.[1];
      if (bunScript) expect(scripts[bunScript]).toBeDefined();
      else expect(spawnSync("test", ["-x", join(ROOT, localCheck)]).status).toBe(0);
    }
  });

  test("`.claude/settings.json` runs the hook before each Bash call", () => {
    const settings = JSON.parse(readFileSync(join(ROOT, ".claude/settings.json"), "utf8"));
    const commands = settings.hooks.PreToolUse.filter(
      (entry: { matcher: string }) => entry.matcher === "Bash",
    ).flatMap((entry: { hooks: { command: string }[] }) => entry.hooks.map((h) => h.command));
    expect(commands).toContain(`"$CLAUDE_PROJECT_DIR"/${GATE_DIR}/block-pr-while-dev-jobs-fail.sh`);
  });
});
