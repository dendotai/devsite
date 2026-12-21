import { describe, expect, test } from "bun:test";
import wanted from "./github-repo-settings.json" with { type: "json" };
import { applyRepoSettings, ghApi } from "./github-repo-settings.mjs";

const REPO = "acme/acme-com";

// An in-memory stand-in for the REST paths the script calls. A live ruleset carries extra parameters, as GitHub returns it, to prove they are not compared.
function fakeGitHub({
  visibility = "private",
  settings = {},
  rulesets = [],
  vulnerabilityAlerts = false,
  securityFixes = true,
  shaPinning = false,
  security = "disabled",
  privateReporting = false,
  labels = [],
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
    securityFixes,
    actions: { enabled: true, allowed_actions: "all", sha_pinning_required: shaPinning },
    privateReporting,
    labels: structuredClone(labels),
    writes: [],
  };
  const api = (method, path, body) => {
    if (method !== "GET") state.writes.push(`${method} ${path}`);
    if (path === `repos/${REPO}` && method === "GET") return state.settings;
    if (path === `repos/${REPO}` && method === "PATCH") return Object.assign(state.settings, body);
    if (path === `repos/${REPO}/vulnerability-alerts`) {
      if (method === "PUT") state.vulnerabilityAlerts = true;
      else if (!state.vulnerabilityAlerts)
        throw new Error(`gh api --method GET ${path}: Not Found (HTTP 404)`);
      return {};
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
    if (path === `repos/${REPO}/labels` && method === "POST") {
      state.labels.push(body);
      return body;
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
  securityFixes: false,
  shaPinning: true,
  labels: wanted.labels,
};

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
      `POST repos/${REPO}/labels`,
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
      "Dependabot security-fix PRs are on",
      "actions are not required to be pinned to a full-length commit SHA",
      'label "stack" is missing',
    ]);
  });

  test("a label of the same name in another case and color is rewritten to the file's values", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      labels: [{ name: "Stack", color: "ededed", description: "" }],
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

describe("applyRepoSettings on a public repo", () => {
  test("a fresh repo also gets secret scanning, push protection and private vulnerability reporting", () => {
    const github = fakeGitHub({ ...SET_ON_EVERY_REPO, visibility: "public" });
    run(github);
    expect(github.state.writes).toEqual([
      `PATCH repos/${REPO}`,
      `PUT repos/${REPO}/private-vulnerability-reporting`,
    ]);
    expect(github.state.settings.security_and_analysis).toEqual(
      wanted.public.security_and_analysis,
    );
  });

  test("an empty About box is reported and never written", () => {
    const github = fakeGitHub({
      ...SET_ON_EVERY_REPO,
      visibility: "public",
      security: "enabled",
      privateReporting: true,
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
