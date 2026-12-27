#!/usr/bin/env bun
// Set the GitHub repo settings a project needs, once. On every repo: the merge rules (a feature PR into `dev` squashes, a release PR into `main` takes a merge commit), Wiki and Projects off, Dependabot alerts and the dependency graph on, Dependabot security-fix PRs off (Renovate opens the security PRs), required SHA pinning of actions, the branches that may deploy to each GitHub environment the repo has, so a run on another branch reads none of its values, and the labels the workflows use (docs/agents/triage-labels.md). On a public repo also: secret scanning with push protection, private vulnerability reporting, issues and pull requests opened by collaborators only, and CodeQL default setup, which GitHub gives free only there and which stays off in a repo with its own `codeql.yml`, because GitHub refuses that workflow's results while it is on; an About box with no description or topics is reported, to be filled once by hand; a repo with no site has no website to fill.
//
//   bun setup/github-repo-settings.mjs                        # the repo of the current folder
//   bun setup/github-repo-settings.mjs --repo <owner>/<name>
//   bun setup/github-repo-settings.mjs --check                # change nothing; fail on each difference
//
// The repo settings, the rulesets, the environments' branches and the labels are in github-repo-settings.json; the other steps are in the code. `gh` must be signed in as a repo admin. Every step is idempotent: a setting, a ruleset or a label already in place is left alone, and a ruleset or a label of the same name that differs is rewritten to the file's values.

import { spawnSync } from "node:child_process";
import { parseArgs } from "node:util";
import fileSettings from "./github-repo-settings.json" with { type: "json" };

/** Calls the GitHub API through `gh api`, which carries the user's sign-in: a REST path, or `graphql` with the query and its variables as the body. */
export function ghApi() {
  return (method, path, body) => {
    const args = ["api", "--method", method, path];
    if (body !== undefined) args.push("--input", "-");
    const result = spawnSync("gh", args, {
      input: body === undefined ? undefined : JSON.stringify(body),
      encoding: "utf8",
      maxBuffer: Infinity,
    });
    if (result.error) throw result.error;
    if (result.status !== 0)
      throw new Error(`gh api --method ${method} ${path}: ${result.stderr.trim()}`);
    return result.stdout ? JSON.parse(result.stdout) : {};
  };
}

const show = (value) => JSON.stringify(Array.isArray(value) ? [...value].sort() : value) ?? "unset";

function settingDifferences(want, live) {
  return Object.entries(want)
    .filter(([key, value]) => show(live[key]) !== show(value))
    .map(([key, value]) => `${key} is ${show(live[key])}, expected ${show(value)}`);
}

// GitHub returns each rule with parameters the file leaves at their default, so only the values the file sets are compared.
function rulesetDifferences(want, live) {
  if (!live) return [`ruleset "${want.name}" is missing`];
  const found = [];
  const differ = (what, liveValue, wantValue) => {
    if (show(liveValue) !== show(wantValue))
      found.push(
        `ruleset "${want.name}": ${what} is ${show(liveValue)}, expected ${show(wantValue)}`,
      );
  };
  differ("enforcement", live.enforcement, want.enforcement);
  differ("branches", live.conditions?.ref_name?.include, want.conditions.ref_name.include);
  for (const rule of want.rules) {
    const liveRule = live.rules?.find((r) => r.type === rule.type);
    if (!liveRule) {
      found.push(`ruleset "${want.name}": the ${rule.type} rule is missing`);
      continue;
    }
    for (const [key, value] of Object.entries(rule.parameters ?? {}))
      differ(`${rule.type}.${key}`, liveRule.parameters?.[key], value);
  }
  return found;
}

function getIfAny(api, path) {
  try {
    return api("GET", path);
  } catch (error) {
    if (String(error.message).includes("HTTP 404")) return undefined;
    throw error;
  }
}

function labelDifferences(want, live) {
  if (!live) return [`label "${want.name}" is missing`];
  return settingDifferences(want, live).map((line) => `label "${want.name}": ${line}`);
}

// Answers false where the endpoint answers 404: `vulnerability-alerts` while the alerts are off, `dependency-graph/sbom/generate-report` while the dependency graph is off.
function found(api, path) {
  try {
    api("GET", path);
    return true;
  } catch (error) {
    if (String(error.message).includes("HTTP 404")) return false;
    throw error;
  }
}

const CREATION_POLICIES_QUERY = `query ($owner: String!, $name: String!) {
  repository(owner: $owner, name: $name) { issueCreationPolicy pullRequestCreationPolicy }
}`;
const UPDATE_REPOSITORY = `mutation ($input: UpdateRepositoryInput!) {
  updateRepository(input: $input) { clientMutationId }
}`;

/**
 * Reads the repo's settings, then either reports each difference (`check`) or fixes it. Returns the differences found before any fix.
 */
export function applyRepoSettings({
  repo,
  check = false,
  api = ghApi(),
  log = console.log,
  wanted = fileSettings,
}) {
  const live = api("GET", `repos/${repo}`);
  const isPublic = live.visibility === "public";
  const steps = [];

  steps.push({
    differences: settingDifferences(wanted.settings, live),
    fix: () => api("PATCH", `repos/${repo}`, wanted.settings),
    done: `Updated the settings of ${repo}.`,
  });

  let listed;
  try {
    listed = api("GET", `repos/${repo}/rulesets?includes_parents=false`);
  } catch (error) {
    if (!String(error.message).includes("Upgrade to GitHub Pro")) throw error;
    log(
      `GitHub offers rulesets on a private repo only on a paid plan, so nothing stops a merge commit into dev or a squash into main in ${repo}.`,
    );
    listed = null;
  }
  for (const want of listed ? wanted.rulesets : []) {
    const id = listed.find((r) => r.name === want.name)?.id;
    const liveRuleset = id === undefined ? undefined : api("GET", `repos/${repo}/rulesets/${id}`);
    steps.push({
      differences: rulesetDifferences(want, liveRuleset),
      fix: () =>
        id === undefined
          ? api("POST", `repos/${repo}/rulesets`, want)
          : api("PUT", `repos/${repo}/rulesets/${id}`, want),
      done: `${id === undefined ? "Created" : "Updated"} the ruleset "${want.name}".`,
    });
  }

  // The alerts can be on while the graph is off, and the snapshot upload then fails. GitHub's docs give one route that turns the graph on: the PUT that turns on the alerts.
  const graphOn = () => found(api, `repos/${repo}/dependency-graph/sbom/generate-report`);
  const alertsOff = !found(api, `repos/${repo}/vulnerability-alerts`);
  const graphOff = !graphOn();
  steps.push({
    differences: [
      ...(alertsOff ? ["Dependabot alerts are off"] : []),
      ...(graphOff ? ["the dependency graph is off"] : []),
    ],
    fix: () => api("PUT", `repos/${repo}/vulnerability-alerts`),
    done: () => {
      if (graphOff && !graphOn())
        return `${alertsOff ? "Turned on Dependabot alerts. " : ""}The dependency graph is still off: turn on "Dependency graph" at https://github.com/${repo}/settings/security_analysis.`;
      const turnedOn = [alertsOff && "Dependabot alerts", graphOff && "the dependency graph"];
      return `Turned on ${turnedOn.filter(Boolean).join(" and ")}.`;
    },
  });

  const securityFixes = api("GET", `repos/${repo}/automated-security-fixes`);
  steps.push({
    differences: securityFixes.enabled ? ["Dependabot security-fix PRs are on"] : [],
    fix: () => api("DELETE", `repos/${repo}/automated-security-fixes`),
    done: "Turned off Dependabot security-fix PRs.",
  });

  // The PUT requires `enabled`, so the live Actions settings are sent back with the one change.
  const actions = api("GET", `repos/${repo}/actions/permissions`);
  steps.push({
    differences: actions.sha_pinning_required
      ? []
      : ["actions are not required to be pinned to a full-length commit SHA"],
    fix: () => {
      const body = { enabled: actions.enabled, sha_pinning_required: true };
      if (actions.allowed_actions !== undefined) body.allowed_actions = actions.allowed_actions;
      api("PUT", `repos/${repo}/actions/permissions`, body);
    },
    done: "Required actions to be pinned to a full-length commit SHA.",
  });

  // A repo with no deploy has no environment, and gets none. The PUT resets what its body leaves out, so the live reviewers and wait timer go back with it. It names neither when the environment has none, because GitHub's Team plan refuses both on a private repo, an empty value included.
  for (const { name, branches } of wanted.environments) {
    const path = `repos/${repo}/environments/${name}`;
    const environment = getIfAny(api, path);
    if (!environment) continue;
    const limited = environment.deployment_branch_policy?.custom_branch_policies === true;
    const policies = limited
      ? api("GET", `${path}/deployment-branch-policies?per_page=100`).branch_policies
      : [];
    const isWanted = (policy) => policy.type !== "tag" && branches.includes(policy.name);
    const live = policies.map((policy) => (policy.type === "tag" ? "tag " : "") + policy.name);
    steps.push({
      differences:
        limited && show(live) === show(branches)
          ? []
          : [
              `environment "${name}" takes deploys from ${limited ? show(live) : "any branch"}, expected ${show(branches)}`,
            ],
      fix: () => {
        if (!limited) {
          const rule = (type) => environment.protection_rules?.find((rule) => rule.type === type);
          const waitTimer = rule("wait_timer");
          const reviewers = rule("required_reviewers");
          api("PUT", path, {
            ...(waitTimer && { wait_timer: waitTimer.wait_timer }),
            ...(reviewers && {
              prevent_self_review: reviewers.prevent_self_review,
              reviewers: reviewers.reviewers.map(({ type, reviewer }) => ({
                type,
                id: reviewer.id,
              })),
            }),
            deployment_branch_policy: { protected_branches: false, custom_branch_policies: true },
          });
        }
        for (const policy of policies.filter((policy) => !isWanted(policy)))
          api("DELETE", `${path}/deployment-branch-policies/${policy.id}`);
        for (const branch of branches.filter(
          (branch) => !policies.some((policy) => isWanted(policy) && policy.name === branch),
        ))
          api("POST", `${path}/deployment-branch-policies`, { name: branch, type: "branch" });
      },
      done: `Limited the environment "${name}" to deploys from ${branches.join(", ")}.`,
    });
  }

  // The PATCH renames through `new_name`, so a label found under another case takes the file's name.
  for (const want of wanted.labels) {
    const path = `repos/${repo}/labels/${encodeURIComponent(want.name)}`;
    const liveLabel = getIfAny(api, path);
    steps.push({
      differences: labelDifferences(want, liveLabel),
      fix: () =>
        liveLabel
          ? api("PATCH", path, {
              new_name: want.name,
              color: want.color,
              description: want.description,
            })
          : api("POST", `repos/${repo}/labels`, want),
      done: `${liveLabel ? "Updated" : "Created"} the label "${want.name}".`,
    });
  }

  const aboutGaps = [];
  if (isPublic) {
    const statuses = (features) =>
      Object.fromEntries(Object.entries(features ?? {}).map(([key, { status }]) => [key, status]));
    steps.push({
      differences: settingDifferences(
        statuses(wanted.public.security_and_analysis),
        statuses(live.security_and_analysis),
      ),
      fix: () =>
        api("PATCH", `repos/${repo}`, {
          security_and_analysis: wanted.public.security_and_analysis,
        }),
      done: "Turned on secret scanning and push protection.",
    });

    const reporting = api("GET", `repos/${repo}/private-vulnerability-reporting`);
    steps.push({
      differences: reporting.enabled ? [] : ["private vulnerability reporting is off"],
      fix: () => api("PUT", `repos/${repo}/private-vulnerability-reporting`),
      done: "Turned on private vulnerability reporting.",
    });

    // REST takes only the policy for pull requests, so both go through GraphQL.
    const [owner, name] = repo.split("/");
    const { data } = api("POST", "graphql", {
      query: CREATION_POLICIES_QUERY,
      variables: { owner, name },
    });
    steps.push({
      differences: settingDifferences(wanted.public.creation_policies, data.repository),
      fix: () =>
        api("POST", "graphql", {
          query: UPDATE_REPOSITORY,
          variables: { input: { repositoryId: live.node_id, ...wanted.public.creation_policies } },
        }),
      done: "Limited new issues and pull requests to collaborators.",
    });

    const codeql = api("GET", `repos/${repo}/code-scanning/default-setup`);
    const ownCodeql = getIfAny(api, `repos/${repo}/contents/.github/workflows/codeql.yml`);
    const state = ownCodeql ? "not-configured" : "configured";
    steps.push({
      differences:
        codeql.state === state
          ? []
          : [
              ownCodeql
                ? "CodeQL default setup is on beside the repo's own codeql.yml"
                : "CodeQL default setup is off",
            ],
      fix: () => api("PATCH", `repos/${repo}/code-scanning/default-setup`, { state }),
      done: `Turned ${ownCodeql ? "off" : "on"} CodeQL default setup.`,
    });

    if (!live.description) aboutGaps.push("About box: no description");
    if (!live.topics?.length) aboutGaps.push("About box: no topics");
  }

  const differences = [...steps.flatMap((s) => s.differences), ...aboutGaps];
  if (differences.length === 0) log(`${repo} already has every setting.`);
  else if (check) for (const line of differences) log(line);
  else {
    for (const step of steps) {
      if (step.differences.length === 0) continue;
      step.fix();
      log(typeof step.done === "function" ? step.done() : step.done);
    }
    for (const line of aboutGaps) log(`${line}: fill it with \`gh repo edit ${repo}\`.`);
  }
  return differences;
}

if (import.meta.main) {
  const { values } = parseArgs({
    options: { repo: { type: "string" }, check: { type: "boolean", default: false } },
  });
  const repo = values.repo ?? ghApi()("GET", "repos/{owner}/{repo}").full_name;
  const differences = applyRepoSettings({ repo, check: values.check });
  if (values.check && differences.length > 0) {
    if (differences.some((line) => !line.startsWith("About box:")))
      console.error(
        `Run \`bun setup/github-repo-settings.mjs --repo ${repo}\` to fix the settings.`,
      );
    if (differences.some((line) => line.startsWith("About box:")))
      console.error(`Fill the About box with \`gh repo edit ${repo}\`.`);
    process.exit(1);
  }
}
