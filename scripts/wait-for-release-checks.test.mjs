import { execFileSync, spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, test } from "vitest";

// A fake `gh api --paginate <url> --jq <filter>` that applies the script's own filter to each page of the answer, as the real one does. A page that is `null` is one GitHub does not give: `gh` then ends with 1 after the pages before it. Each look of the script takes the next of the answers, and the last one stays.
const fakeGh = `#!/usr/bin/env bash
case "$3" in
  */check-runs*) kind=checks; path=check-runs ;;
  *) kind=runs; path=actions/runs ;;
esac
echo "$3" >> "$FAKE/calls"
turn=$(grep -c "$path" "$FAKE/calls")
pages=$(jq -c --argjson turn "$turn" --arg kind "$kind" '(.[$turn - 1] // .[-1])[$kind][]' "$FAKE/answers.json")
while read -r page; do
  [ "$page" != null ] || { echo "HTTP 502" >&2; exit 1; }
  jq -c "$5" <<<"$page"
done <<<"$pages"
`;

/** @type {(cwd: string, ...args: string[]) => string} */
const git = (cwd, ...args) =>
  execFileSync(
    "git",
    [
      ...["user.name=Ada", "user.email=ada@example.com", "commit.gpgsign=false"].flatMap((set) => [
        "-c",
        set,
      ]),
      ...args,
    ],
    { cwd, encoding: "utf8" },
  ).trim();

let nextId = 1;
// One workflow run with its checks, as `{ <check>: <conclusion> }`. A conclusion of `null` is a check that still runs. A run with no file is a check of another app.
/** @type {(file: string | undefined, checks: Record<string, string | null>) => { file: string | undefined, suite: number, checks: Record<string, string | null> }} */
const run = (file, checks) => ({ file, suite: nextId++, checks });

/** @param {ReturnType<typeof run>[]} runs */
const answer = (runs) => ({
  checks: [
    {
      check_runs: runs.flatMap(({ suite, checks }) =>
        Object.entries(checks).map(([name, conclusion]) => ({
          id: nextId++,
          name,
          status: conclusion ? "completed" : "in_progress",
          conclusion,
          check_suite: { id: suite },
        })),
      ),
    },
  ],
  runs: [
    {
      workflow_runs: runs
        .filter(({ file }) => file)
        .map(({ file, suite }) => ({ check_suite_id: suite, path: `.github/workflows/${file}` })),
    },
  ],
});

/** @type {(answers: unknown[], options?: { change?: (repo: string) => void }) => { status: number | null, output: string, calls: string[], head: string }} */
function gate(answers, { change = () => {} } = {}) {
  const dir = mkdtempSync(join(tmpdir(), "release-checks-"));
  const repo = join(dir, "repo");
  mkdirSync(repo);
  git(repo, "init", "--quiet", "--initial-branch=main");
  git(repo, "commit", "--quiet", "--allow-empty", "-m", "first");
  git(repo, "switch", "--quiet", "-c", "dev");
  writeFileSync(join(repo, "file"), "dev");
  git(repo, "add", ".");
  git(repo, "commit", "--quiet", "-m", "work");
  const head = git(repo, "rev-parse", "HEAD");
  git(repo, "switch", "--quiet", "main");
  git(repo, "merge", "--quiet", "--no-ff", "-m", "release", "dev");
  change(repo);
  mkdirSync(join(dir, "bin"));
  writeFileSync(join(dir, "answers.json"), JSON.stringify(answers));
  writeFileSync(join(dir, "calls"), "");
  writeFileSync(join(dir, "bin/gh"), fakeGh);
  // The script pauses between two looks.
  writeFileSync(join(dir, "bin/sleep"), "#!/bin/sh\n");
  for (const name of ["gh", "sleep"]) chmodSync(join(dir, "bin", name), 0o755);
  const { status, stdout, stderr } = spawnSync(
    join(import.meta.dirname, "wait-for-release-checks.sh"),
    ["acme/tool", git(repo, "rev-parse", "HEAD")],
    {
      cwd: repo,
      encoding: "utf8",
      env: { ...process.env, PATH: `${join(dir, "bin")}:${process.env.PATH}`, FAKE: dir },
    },
  );
  const calls = readFileSync(join(dir, "calls"), "utf8").trim().split("\n");
  rmSync(dir, { recursive: true });
  return { status, output: (stdout + stderr).replaceAll(head, "<head>"), calls, head };
}

const ci = run("ci.yml", { check: "success", "unit-test-exceptions": "skipped" });
/** @param {number} count */
const passed = (count) => ({
  status: 0,
  output: `Every check of the release PR's head <head> passed: ${count} check runs\n`,
});
/** @param {string[]} lines */
const blockedBy = (...lines) => ({
  status: 1,
  output: `These checks of the release PR's head <head> did not pass:\n${lines.join("\n")}\n`,
});

describe("scripts/wait-for-release-checks.sh", () => {
  test("passes when every check on the release PR's head passed, the checks of other apps too", () => {
    const codeql = run(undefined, { CodeQL: "neutral" });
    const result = gate([answer([ci, codeql])]);
    expect(result).toMatchObject(passed(3));
    expect(result.calls).toEqual([
      `repos/acme/tool/commits/${result.head}/check-runs?per_page=100`,
      `repos/acme/tool/actions/runs?head_sha=${result.head}&per_page=100`,
    ]);
  });

  test("ignores a cancelled check of maintenance and renovate, which a newer run stopped", () => {
    const runs = [
      run("maintenance.yml", { "report-red-workflows": "cancelled" }),
      run("renovate.yml", { renovate: "cancelled" }),
      // GitHub can name the ref after the path.
      run("renovate.yml@refs/heads/dev", { renovate: "cancelled" }),
    ];
    expect(gate([answer([ci, ...runs])])).toMatchObject(passed(2));
    expect(gate([answer(runs)])).toMatchObject({
      status: 1,
      output: "No check ran on the release PR's head <head>\n",
    });
  });

  test("stops on a failed check of maintenance and renovate, and on a cancelled one of any other workflow or app", () => {
    const runs = [
      run("maintenance.yml", { "report-red-workflows": "failure" }),
      run("renovate.yml", { renovate: "timed_out" }),
      run("ci.yml", { check: "cancelled" }),
      run(undefined, { renovate: "cancelled" }),
    ];
    expect(gate([answer([ci, ...runs])])).toMatchObject(
      blockedBy(
        "report-red-workflows: failure",
        "renovate: timed_out",
        "check: cancelled",
        "renovate: cancelled",
      ),
    );
  });

  test("takes the newest release-blockers check, whatever the order of the answer", () => {
    /** @param {string} conclusion */
    const blockers = (conclusion) =>
      run("release-blockers.yml", { "release-blockers": conclusion });
    const lifted = answer([ci, blockers("failure"), blockers("cancelled"), blockers("success")]);
    expect(gate([lifted])).toMatchObject(passed(3));
    lifted.checks[0]?.check_runs.reverse();
    expect(gate([lifted])).toMatchObject(passed(3));
    expect(gate([answer([ci, blockers("success"), blockers("failure")])])).toMatchObject(
      blockedBy("release-blockers: failure"),
    );
  });

  test("stops on a red check of any other workflow that a later run passed", () => {
    const red = run("ci.yml", { check: "failure" });
    expect(gate([answer([red, ci])])).toMatchObject(blockedBy("check: failure"));
  });

  test("waits for a check that still runs", () => {
    const running = run("ci.yml", { check: null, build: null });
    const result = gate([answer([running]), answer([ci])]);
    expect(result).toMatchObject({
      status: 0,
      output: `Waiting for: check build\n${passed(2).output}`,
    });
  });

  test.each(["checks", "runs"])(
    "fails when GitHub does not give a later page of the %s",
    (kind) => {
      const pages = answer([ci]);
      const broken = {
        ...pages,
        [kind]: [...pages[/** @type {"checks" | "runs"} */ (kind)], null],
      };
      expect(gate([broken])).toMatchObject({ status: 1, output: "HTTP 502\n" });
    },
  );

  test("reads every page", () => {
    const pages = answer([ci]);
    const second = answer([run("release-blockers.yml", { "release-blockers": "failure" })]);
    pages.checks.push(...second.checks);
    pages.runs.push(...second.runs);
    expect(gate([pages])).toMatchObject(blockedBy("release-blockers: failure"));
  });

  test("stops on a push that is no merged release PR, and on a merge that changes files", () => {
    const direct = gate([answer([ci])], {
      change: (repo) => git(repo, "commit", "--quiet", "--allow-empty", "-m", "direct"),
    });
    expect(direct.status).toBe(1);
    expect(direct.output).toContain("has no second parent");
    const changed = gate([answer([ci])], {
      change: (repo) => {
        writeFileSync(join(repo, "file"), "other");
        git(repo, "commit", "--quiet", "--all", "--amend", "-m", "release");
      },
    });
    expect(changed.status).toBe(1);
    expect(changed.output).toContain("so no check ran on them");
  });
});
