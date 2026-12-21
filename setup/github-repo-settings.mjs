#!/usr/bin/env bun
// Set the GitHub repo settings a project needs, once. On every repo: the merge rules (a feature PR into `dev` squashes, a release PR into `main` takes a merge commit), Wiki and Projects off, Dependabot alerts on, Dependabot security-fix PRs off (Renovate opens the security PRs), required SHA pinning of actions, and the label `stack`, which marks work that comes from the Stack template. On a public repo also: secret scanning with push protection and private vulnerability reporting, which GitHub gives free only there. CodeQL default setup stays off, because .github/workflows/codeql.yml is the advanced setup; an About box with no description or topics is reported, to be filled once by hand; a repo with no site has no website to fill.
//
//   bun setup/github-repo-settings.mjs                        # the repo of the current folder
//   bun setup/github-repo-settings.mjs --repo <owner>/<name>
//   bun setup/github-repo-settings.mjs --check                # change nothing; fail on each difference
//
// The repo settings, the rulesets and the labels are in github-repo-settings.json; the other steps are in the code. `gh` must be signed in as a repo admin. Every step is idempotent: a setting, a ruleset or a label already in place is left alone, and a ruleset or a label of the same name that differs is rewritten to the file's values.

import { parseArgs } from "node:util";
import wanted from "./github-repo-settings.json" with { type: "json" };

/**
 * Calls the GitHub REST API through `gh api`, which carries the user's sign-in. `spawn` is injectable so a test runs the script against a fake.
 */
export function ghApi({ spawn = Bun.spawnSync } = {}) {
  return (method, path, body) => {
    const args = ["gh", "api", "--method", method, path];
    if (body !== undefined) args.push("--input", "-");
    const result = spawn(args, {
      stdin: body === undefined ? "ignore" : Buffer.from(JSON.stringify(body)),
      stdout: "pipe",
      stderr: "pipe",
    });
    if (result.exitCode !== 0)
      throw new Error(`gh api --method ${method} ${path}: ${result.stderr.toString().trim()}`);
    const text = result.stdout.toString();
    return text ? JSON.parse(text) : {};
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

function labelIfAny(api, path) {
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

// The endpoint answers 204 when the alerts are on and 404 when they are off.
function vulnerabilityAlertsOn(api, repo) {
  try {
    api("GET", `repos/${repo}/vulnerability-alerts`);
    return true;
  } catch (error) {
    if (String(error.message).includes("HTTP 404")) return false;
    throw error;
  }
}

/**
 * Reads the repo's settings, then either reports each difference (`check`) or fixes it. Returns the differences found before any fix.
 */
export function applyRepoSettings({ repo, check = false, api = ghApi(), log = console.log }) {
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

  steps.push({
    differences: vulnerabilityAlertsOn(api, repo) ? [] : ["Dependabot alerts are off"],
    fix: () => api("PUT", `repos/${repo}/vulnerability-alerts`),
    done: "Turned on Dependabot alerts.",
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

  // The PATCH renames through `new_name`, so a label found under another case takes the file's name.
  for (const want of wanted.labels) {
    const path = `repos/${repo}/labels/${encodeURIComponent(want.name)}`;
    const liveLabel = labelIfAny(api, path);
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
      log(step.done);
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
