import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";
import wanted from "./github-repo-settings.json" with { type: "json" };
import { applyRepoSettings, ghApi } from "./github-repo-settings.mjs";

const REPO = "acme/acme-com";

// The labels of the template update issue. A public project has no `.stack/` and no such issue, and still uses `stack`.
const UPDATE_ISSUE = join(import.meta.dirname, "../.stack/update-issue.mjs");
const updateIssueLabels = existsSync(UPDATE_ISSUE)
  ? (await import(UPDATE_ISSUE)).issueLabels(["p2"])
  : ["stack"];

// An in-memory stand-in for the REST paths the script calls. A live ruleset carries extra parameters, as GitHub returns it, to prove they are not compared.
function fakeGitHub({
  visibility = "private",
  settings = {},
  rulesets = [],
  vulnerabilityAlerts = false,
  dependencyGraph = false,
  alertsPutTurnsOnGraph = true,
  securityFixes = true,
  shaPinning = false,
  security = "disabled",
  privateReporting = false,
  codeql = "not-configured",
  ownCodeql = false,
  labels = [],
  environments = {},
} = {}) {
  const state = {
    settings: {
      visibility,
      allow_merge_commit: true,
      allow_squash_merge: true,
      allow_rebase_merge: true,
      squash_merge_commit_title: "COMMIT_OR_PR_TITLE",
      squash_merge_commit_message: "COMMIT_MESSAGES",
      delete_branch_on_merge: false,
      has_wiki: true,
      has_projects: true,
      description: "Widgets for every page",
      homepage: "https://acme.example",
      topics: ["widget"],
      security_and_analysis: {
        secret_scanning: { status: security },
        secret_scanning_push_protection: { status: security },
      },
      ...settings,
    },
    rulesets: rulesets.map((r, i) => ({ id: i + 1, ...structuredClone(r) })),
    vulnerabilityAlerts,
    dependencyGraph,
    securityFixes,
    actions: { enabled: true, allowed_actions: "all", sha_pinning_required: shaPinning },
    privateReporting,
    codeql,
    labels: structuredClone(labels),
    environments: structuredClone(environments),
    writes: [],
  };
  const api = (method, path, body) => {
    if (method !== "GET") state.writes.push(`${method} ${path}`);
    if (path === `repos/${REPO}` && method === "GET") return state.settings;
    if (path === `repos/${REPO}` && method === "PATCH") return Object.assign(state.settings, body);
    if (path === `repos/${REPO}/vulnerability-alerts`) {
      if (method === "PUT") {
        state.vulnerabilityAlerts = true;
        if (alertsPutTurnsOnGraph) state.dependencyGraph = true;
      } else if (!state.vulnerabilityAlerts)
        throw new Error(`gh api --method GET ${path}: Not Found (HTTP 404)`);
      return {};
    }
    if (path === `repos/${REPO}/dependency-graph/sbom/generate-report` && method === "GET") {
      if (!state.dependencyGraph)
        throw new Error(`gh api --method GET ${path}: Not Found (HTTP 404)`);
      return {
        sbom_url: `https://api.github.com/repos/${REPO}/dependency-graph/sbom/fetch-report/1`,
      };
    }
    if (path === `repos/${REPO}/automated-security-fixes`) {
      if (method === "DELETE") state.securityFixes = false;
      return { enabled: state.securityFixes, paused: false };
    }
    if (path === `repos/${REPO}/actions/permissions`) {
      if (method === "PUT") state.actions = body;
      return state.actions;
    }
    if (path === `repos/${REPO}/private-vulnerability-reporting`) {
      if (method === "PUT") state.privateReporting = true;
      return { enabled: state.privateReporting };
    }
    if (path === `repos/${REPO}/code-scanning/default-setup`) {
      if (method === "PATCH") state.codeql = body.state;
      return { state: state.codeql };
    }
    if (path === `repos/${REPO}/contents/.github/workflows/codeql.yml`) {
      if (!ownCodeql) throw new Error(`gh api --method GET ${path}: Not Found (HTTP 404)`);
      return { name: "codeql.yml" };
    }
    if (path === `repos/${REPO}/labels` && method === "POST") {
      state.labels.push(body);
      return body;
    }
    const [, environmentName, policyPath] =
      path.match(/\/environments\/(\w+)(\/deployment-branch-policies.*)?$/) ?? [];
    if (environmentName) {
      const environment = state.environments[environmentName];
      if (!environment) throw new Error(`gh api --method ${method} ${path}: Not Found (HTTP 404)`);
      const { settings, policies } = environment;
      if (policyPath === undefined) {
        if (method === "PUT") {
          // GitHub answers 422 to a protection field with no rule behind it on a private repo of a Team plan, a zero or null value included.
          const hasRule = (type) => settings.protection_rules.some((rule) => rule.type === type);
          for (const [field, type] of [
            ["wait_timer", "wait_timer"],
            ["prevent_self_review", "required_reviewers"],
            ["reviewers", "required_reviewers"],
          ])
            if (field in body && !hasRule(type))
              throw new Error(`gh api --method PUT ${path}: ${field} refused (HTTP 422)`);
          environment.put = body;
        }
        if (method === "PUT") settings.deployment_branch_policy = body.deployment_branch_policy;
        return settings;
      }
      if (method === "POST") policies.push({ id: policies.length + 1, ...body });
      if (method === "DELETE")
        environment.policies = policies.filter(({ id }) => id !== Number(policyPath.split("/")[2]));
      return { branch_policies: environment.policies };
    }
    const labelName = path.match(/\/labels\/([^/]+)$/)?.[1];
    if (labelName) {
      const label = state.labels.find((l) => l.name.toLowerCase() === labelName.toLowerCase());
      if (!label) throw new Error(`gh api --method ${method} ${path}: Not Found (HTTP 404)`);
      if (method === "PATCH") {
        const { new_name, ...rest } = body;
        Object.assign(label, rest, { name: new_name });
      }
      return label;
    }
    if (path === `repos/${REPO}/rulesets?includes_parents=false`)
      return state.rulesets.map(({ id, name }) => ({ id, name }));
    if (path === `repos/${REPO}/rulesets` && method === "POST") {
      state.rulesets.push({ id: state.rulesets.length + 1, ...body });
      return {};
    }
    const id = Number(path.match(/rulesets\/(\d+)$/)?.[1]);
    const ruleset = state.rulesets.find((r) => r.id === id);
    if (method === "GET" && ruleset) {
      return {
        ...ruleset,
        rules: ruleset.rules.map((r) => ({
          ...r,
          parameters: { ...r.parameters, require_extra_approval_for_unattributed_changes: true },
        })),
      };
    }
    if (method === "PUT" && ruleset) return Object.assign(ruleset, body);
    throw new Error(`unexpected ${method} ${path}`);
  };
  return { state, api };
}

const run = (github, options = {}) => {
  const lines = [];
  const differences = applyRepoSettings({
    repo: REPO,
    api: github.api,
    log: (line) => lines.push(line),
    ...options,
  });
  return { differences, lines };
};

const SET_ON_EVERY_REPO = {
  settings: wanted.settings,
  rulesets: wanted.rulesets,
  vulnerabilityAlerts: true,
  dependencyGraph: true,
  securityFixes: false,
  shaPinning: true,
  labels: wanted.labels,
};

test("the file lists exactly the labels that the workflows and their scripts name", () => {
  const root = join(import.meta.dirname, "..");
  const namesIn = (glob, ...patterns) =>
    [...new Bun.Glob(glob).scanSync({ cwd: root, dot: true })]
      .filter((path) => !path.includes("node_modules/") && !path.includes(".test."))
      .map((path) => readFileSync(join(root, path), "utf8"))
      .flatMap((text) => patterns.flatMap((pattern) => [...text.matchAll(pattern)]))
      .flatMap(([, names]) => names.split(" "));
  const used = new Set([
    ...namesIn(
      ".github/workflows/*.yml",
      /--(?:add-|remove-)?label ([a-z][\w-]*)/g,
      /for label in ([\w -]+);/g,
    ),
    // `"p0"` and `"p1"` reach `--label` through a variable.
    ...namesIn("{checks,maintenance}/**/*.mjs", /"--(?:add-)?label",\s*"([\w-]+)"/g, /"(p\d)"/g),
    ...updateIssueLabels,
  ]);
  expect(wanted.labels.map(({ name }) => name).sort()).toEqual([...used].sort());
});

describe("applyRepoSettings on a private repo", () => {
  test("a fresh repo gets every setting of every repo, and none of a public one", () => {
    const github = fakeGitHub();
    run(github);
    expect(github.state.writes).toEqual([
      `PATCH repos/${REPO}`,
      `POST repos/${REPO}/rulesets`,
      `POST repos/${REPO}/rulesets`,
      `PUT repos/${REPO}/vulnerability-alerts`,
      `DELETE repos/${REPO}/automated-security-fixes`,
      `PUT repos/${REPO}/actions/permissions`,
      ...wanted.labels.map(() => `POST repos/${REPO}/labels`),
    ]);
    expect(github.state.settings).toMatchObject(wanted.settings);
    expect(github.state.labels).toEqual(wanted.labels);
    expect(github.state.rulesets.map((r) => r.name)).toEqual([
      "Feature PRs squash",
      "Release PRs use a merge commit",
    ]);
    expect(github.state.actions).toEqual({
      enabled: true,
      allowed_actions: "all",
      sha_pinning_required: true,
    });
    expect(github.state.dependencyGraph).toBe(true);
  });

  test("a repo with Dependabot alerts on and the dependency graph off gets the graph turned on", () => {
    const github = fakeGitHub({ ...SET_ON_EVERY_REPO, dependencyGraph: false });
    const { differences, lines } = run(github);
    expect(differences).toEqual(["the dependency graph is off"]);
    expect(github.state.writes).toEqual([`PUT repos/${REPO}/vulnerability-alerts`]);
    expect(github.state.dependencyGraph).toBe(true);
    expect(lines).toEqual(["Turned on the dependency graph."]);
  });

  test("a dependency graph the API leaves off is named with the settings page that turns it on", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      dependencyGraph: false,
      alertsPutTurnsOnGraph: false,
    });
    const { lines } = run(github);
    expect(github.state.dependencyGraph).toBe(false);
    expect(lines).toEqual([
      `The dependency graph is still off: turn on "Dependency graph" at https://github.com/${REPO}/settings/security_analysis.`,
    ]);
  });

  test("a repo already set writes nothing, and an empty About box is not reported", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      settings: { ...wanted.settings, description: null, topics: [], homepage: null },
    });
    const { differences, lines } = run(github);
    expect(differences).toEqual([]);
    expect(github.state.writes).toEqual([]);
    expect(lines).toEqual([`${REPO} already has every setting.`]);
  });

  test("a ruleset of the same name with another merge method is replaced in place", () => {
    const drifted = structuredClone(wanted.rulesets[0]);
    drifted.rules[0].parameters.allowed_merge_methods = ["merge", "squash"];
    const github = fakeGitHub({ ...SET_ON_EVERY_REPO, rulesets: [drifted, wanted.rulesets[1]] });
    run(github);
    expect(github.state.writes).toEqual([`PUT repos/${REPO}/rulesets/1`]);
    expect(github.state.rulesets[0].rules[0].parameters.allowed_merge_methods).toEqual(["squash"]);
  });

  test("a repo on a free plan gets the settings and a notice in place of the rulesets", () => {
    const github = fakeGitHub({ ...SET_ON_EVERY_REPO, rulesets: [] });
    const api = (method, path, body) => {
      if (path.includes("/rulesets"))
        throw new Error(
          `gh api --method ${method} ${path}: Upgrade to GitHub Pro or make this repository public to enable this feature. (HTTP 403)`,
        );
      return github.api(method, path, body);
    };
    const { lines } = run({ ...github, api });
    expect(github.state.writes).toEqual([]);
    expect(lines[0]).toStartWith("GitHub offers rulesets on a private repo only on a paid plan");
  });

  test("--check names each difference and changes nothing", () => {
    const github = fakeGitHub({ rulesets: [wanted.rulesets[1]] });
    const { differences, lines } = run(github, { check: true });
    expect(github.state.writes).toEqual([]);
    expect(lines).toEqual(differences);
    expect(differences).toEqual([
      "allow_rebase_merge is true, expected false",
      'squash_merge_commit_title is "COMMIT_OR_PR_TITLE", expected "PR_TITLE"',
      "delete_branch_on_merge is false, expected true",
      "has_wiki is true, expected false",
      "has_projects is true, expected false",
      'ruleset "Feature PRs squash" is missing',
      "Dependabot alerts are off",
      "the dependency graph is off",
      "Dependabot security-fix PRs are on",
      "actions are not required to be pinned to a full-length commit SHA",
      ...wanted.labels.map(({ name }) => `label "${name}" is missing`),
    ]);
  });

  test("a label of the same name in another case and color is rewritten to the file's values", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      labels: [{ name: "Stack", color: "ededed", description: "" }, ...wanted.labels.slice(1)],
    });
    const { differences } = run(github);
    expect(differences).toEqual([
      'label "stack": name is "Stack", expected "stack"',
      'label "stack": color is "ededed", expected "1d76db"',
      `label "stack": description is "", expected ${JSON.stringify(wanted.labels[0].description)}`,
    ]);
    expect(github.state.writes).toEqual([`PATCH repos/${REPO}/labels/stack`]);
    expect(github.state.labels).toEqual(wanted.labels);
  });
});

describe("applyRepoSettings on a repo with environments", () => {
  const anyBranch = (protection_rules = []) => ({
    settings: { deployment_branch_policy: null, protection_rules },
    policies: [],
  });
  const limitedTo = (...names) => ({
    settings: {
      deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
      protection_rules: [{ type: "branch_policy" }],
    },
    policies: names.map((name, i) => ({ id: i + 1, name, type: "branch" })),
  });
  const branchesOf = ({ state }, name) => state.environments[name].policies.map((p) => p.name);

  test("prod takes deploys from main alone and dev from dev alone, and an e2e environment stays open", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      environments: { prod: anyBranch(), dev: anyBranch(), e2e: anyBranch() },
    });
    const { differences } = run(github);
    expect(differences).toEqual([
      'environment "prod" takes deploys from any branch, expected ["main"]',
      'environment "dev" takes deploys from any branch, expected ["dev"]',
    ]);
    expect(branchesOf(github, "prod")).toEqual(["main"]);
    expect(branchesOf(github, "dev")).toEqual(["dev"]);
    expect(github.state.environments.e2e).toEqual(anyBranch());
    expect(run(github).differences).toEqual([]);
  });

  test("a rule for every PR's ref on prod is removed", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      environments: { prod: limitedTo("main", "refs/pull/*/merge") },
    });
    run(github);
    expect(github.state.writes).toEqual([
      `DELETE repos/${REPO}/environments/prod/deployment-branch-policies/2`,
    ]);
    expect(branchesOf(github, "prod")).toEqual(["main"]);
  });

  // GitHub's Team plan answers 422 to a reviewer or a wait timer on a private repo, an empty one included.
  test("an environment with no reviewer and no wait timer sends neither", () => {
    const github = fakeGitHub({ ...SET_ON_EVERY_REPO, environments: { prod: anyBranch() } });
    run(github);
    expect(github.state.environments.prod.put).toEqual({
      deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
    });
  });

  test("the reviewers and the wait timer of an environment stay", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      environments: {
        prod: anyBranch([
          { type: "wait_timer", wait_timer: 5 },
          {
            type: "required_reviewers",
            prevent_self_review: true,
            reviewers: [{ type: "User", reviewer: { id: 7, login: "ada" } }],
          },
        ]),
      },
    });
    run(github);
    expect(github.state.environments.prod.put).toMatchObject({
      wait_timer: 5,
      prevent_self_review: true,
      reviewers: [{ type: "User", id: 7 }],
    });
  });
});

describe("applyRepoSettings on a public repo", () => {
  test("a fresh repo also gets secret scanning, push protection, private vulnerability reporting and CodeQL", () => {
    const github = fakeGitHub({ ...SET_ON_EVERY_REPO, visibility: "public" });
    run(github);
    expect(github.state.writes).toEqual([
      `PATCH repos/${REPO}`,
      `PUT repos/${REPO}/private-vulnerability-reporting`,
      `PATCH repos/${REPO}/code-scanning/default-setup`,
    ]);
    expect(github.state.settings.security_and_analysis).toEqual(
      wanted.public.security_and_analysis,
    );
    expect(github.state.codeql).toBe("configured");
  });

  test("CodeQL default setup is turned off in a repo with its own codeql.yml, and stays off", () => {
    const set = {
      ...SET_ON_EVERY_REPO,
      visibility: "public",
      security: "enabled",
      privateReporting: true,
      ownCodeql: true,
    };
    const github = fakeGitHub({ ...set, codeql: "configured" });
    run(github);
    expect(github.state.codeql).toBe("not-configured");
    expect(run(fakeGitHub(set)).differences).toEqual([]);
  });

  test("an empty About box is reported and never written", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      visibility: "public",
      security: "enabled",
      privateReporting: true,
      codeql: "configured",
      settings: { ...wanted.settings, description: "", topics: [], homepage: null },
    });
    const { differences, lines } = run(github);
    expect(github.state.writes).toEqual([]);
    expect(differences).toEqual(["About box: no description", "About box: no topics"]);
    expect(lines).toEqual([
      `About box: no description: fill it with \`gh repo edit ${REPO}\`.`,
      `About box: no topics: fill it with \`gh repo edit ${REPO}\`.`,
    ]);
  });

  test("a repo already set writes nothing", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      visibility: "public",
      security: "enabled",
      privateReporting: true,
      codeql: "configured",
    });
    const { differences } = run(github);
    expect(differences).toEqual([]);
    expect(github.state.writes).toEqual([]);
  });
});

describe("ghApi", () => {
  test("passes the body on stdin and reads the JSON answer", () => {
    const calls = [];
    const api = ghApi({
      spawn: (args, options) => {
        calls.push({ args, stdin: options.stdin.toString() });
        return { exitCode: 0, stdout: Buffer.from('{"id":7}'), stderr: Buffer.from("") };
      },
    });
    expect(api("POST", "repos/a/b/rulesets", { name: "x" })).toEqual({ id: 7 });
    expect(calls).toEqual([
      {
        args: ["gh", "api", "--method", "POST", "repos/a/b/rulesets", "--input", "-"],
        stdin: '{"name":"x"}',
      },
    ]);
  });

  test("a failed call throws with gh's error", () => {
    const api = ghApi({
      spawn: () => ({
        exitCode: 1,
        stdout: Buffer.from(""),
        stderr: Buffer.from("HTTP 403: Must have admin rights\n"),
      }),
    });
    expect(() => api("GET", "repos/a/b")).toThrow(
      "gh api --method GET repos/a/b: HTTP 403: Must have admin rights",
    );
  });
});
