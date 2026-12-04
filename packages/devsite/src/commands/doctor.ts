/**
 * devsite doctor — checks the node first, prints how this machine is set up, then checks the outcomes devsite needs, whoever set them up. It writes nothing and runs no sudo, so it is safe to run any time; it exits 1 on any red check, so a script can use it as a gate.
 */
import { existsSync } from "node:fs";
import { sep } from "node:path";
import { initPrintsJson } from "../caddy-json";
import {
  caddyChecks,
  certTarget,
  JSON_FIX,
  nodeChecks,
  peerChecks,
  portOf,
  printSection,
  type Result,
  tailnetListenerChecks,
} from "../checks";
import { NODE_PORT } from "../client.mjs";
import { type CliContext, processContext } from "../context";
import { appPath, type NodeAnswer, nodeAddress, readNode, readPeers } from "../devsite-app";
import { type DnsmasqProbe, describeDnsmasq, dnsmasqPaths, probeDnsmasq } from "../dnsmasq";
import { type CaddyInstall, describeKind, findCaddy, unknownFix } from "../install";
import { BOLD, GREEN, type Paint, painter, plural, RED } from "../io";
import { hasSecret, SECRET_ITEM_DESCRIPTION } from "../keychain";
import { peerIpOf, type Status } from "../node-api";
import { nodeLog, settingsFile, supportDir } from "../paths";
import { discoverProjects, type RepoProject } from "../repo";
import { readSettings } from "../settings";
import { findStorage, type Storage } from "../storage";
import { tailscaleChecks } from "../tailscale";
import { caddyfileBackups, refuseRoot } from "./init";

// The Setup section names each place devsite writes, written or not, so a user sees every place to look.
const pathOrMissing = (path: string, missing: string) =>
  existsSync(path) ? path : `${path} (${missing})`;
const pathOrNotWritten = (path: string) => pathOrMissing(path, "not written");

function printSetup(
  install: CaddyInstall,
  storage: Storage | null,
  dns: DnsmasqProbe,
  ctx: CliContext,
  paint: Paint,
) {
  const line = (s: string) => ctx.stdout.write(`  ${s}\n`);
  const dnsmasqLines = () => {
    const root = dnsmasqPaths(ctx);
    line(`dnsmasq: ${describeDnsmasq(dns)}`);
    line(`devsite's root files: ${[root.conf, root.watcher].map(pathOrNotWritten).join(", ")}`);
    line(`devsite's dnsmasq LaunchDaemon: ${pathOrNotWritten(root.plist)}`);
  };
  ctx.stdout.write(`\n${paint(BOLD, "Setup")}\n`);
  line(`devsite's files: ${supportDir(ctx.env)}`);
  line(`devsite's settings: ${settingsFile(ctx.env)}`);
  line(`devsite.app: ${pathOrMissing(appPath(ctx), "not installed")}`);
  line(`devsite node log: ${nodeLog(ctx.env)}`);
  line(`Tailscale secret: ${SECRET_ITEM_DESCRIPTION}${hasSecret(ctx) ? "" : " (not stored)"}`);
  if (install.kind === "unknown") {
    line(`Caddy: an install devsite does not know (${install.why})`);
    dnsmasqLines();
    return;
  }
  line(`Caddy: ${describeKind(install)}`);
  line(
    install.config === null
      ? `Caddy config: none (${install.configSource})`
      : `Caddy config: ${install.config} (${install.configSource})`,
  );
  if (install.configKind === "caddyfile") {
    line(`devsite's Caddy config: ${install.devsiteDir}`);
    if (install.config !== null) {
      const { first, last } = caddyfileBackups(install.config);
      const backups = [first, last].map(pathOrNotWritten);
      line(`Caddyfile backups: ${backups.join(", ")}`);
    }
  }
  line(`Caddy log: ${install.log ?? "unknown"}`);
  line(
    `Service manager: ${install.manager ?? (install.installed ? "none, Caddy does not run" : "none, Caddy is not installed")}`,
  );
  line(`Runs as: ${install.user === "root" ? "root" : "you"} (${install.userSource})`);
  if (storage !== null)
    line(`Caddy storage: ${storage.root ?? "not read by devsite"} (${storage.source})`);
  dnsmasqLines();
}

// A name the node holds for a folder outside this repo belongs to another project: the two would take turns at one URL.
function repoChecks(projects: RepoProject[], node: NodeAnswer, repoRoot: string): Result[] {
  if (!node.ok) {
    return [
      {
        state: "skipped",
        label: "this repo's names on the devsite node",
        detail: "the node does not answer",
      },
    ];
  }
  return projects.map((r): Result => {
    const label = `${r.name} is used by this repo only`;
    const held = node.status.projects[r.name];
    const inRepo =
      held === undefined || held.folder === repoRoot || held.folder.startsWith(repoRoot + sep);
    return inRepo
      ? { state: "green", label }
      : {
          state: "red",
          label,
          detail: `the project in ${held.folder} uses it too`,
          fix: `pick another devSite.name for ${r.project}`,
        };
  });
}

// The port the OS gave the node on the Tailscale IP the other machines call, which the node tells them, with this machine's Tailscale name; undefined while the node listens on the peer port or a fallback port.
function osFallbackPortOf(
  status: Status,
  peerPort: number,
): { machine: string; port: number } | undefined {
  const listeners = status.tailnetListeners ?? [];
  const ipOf = (address: string) =>
    address.slice(0, address.lastIndexOf(":")).replace(/^\[|\]$/g, "");
  const told = peerIpOf(listeners.map((l) => ipOf(l.address)));
  const fallback = listeners.find((l) => ipOf(l.address) === told)?.fallback;
  if (fallback === undefined || status.tailnetName === undefined) return undefined;
  const port = portOf(fallback);
  return port >= peerPort && port <= peerPort + 4
    ? undefined
    : { machine: status.tailnetName, port };
}

export async function doctor(ctx: CliContext = processContext()): Promise<number> {
  if (refuseRoot("doctor", ctx)) return 1;
  const read = readSettings(ctx);
  if (!read.ok) {
    ctx.stderr.write(`${read.error}\n`);
    return 1;
  }
  const paint = painter(ctx.stdout, ctx);
  ctx.stdout.write(`${paint(BOLD, "devsite doctor")}\n`);

  const node = await readNode();
  const results = nodeChecks(node, ctx);
  if (node.ok) results.push(...tailnetListenerChecks(node.status.tailnetListeners ?? [], ctx));
  printSection(`devsite node (${nodeAddress()})`, results, paint, ctx);

  const install = findCaddy(read.settings, ctx);
  const storage = install.kind === "unknown" ? null : await findStorage(install, ctx);
  const peerStates = node.ok ? await readPeers() : [];
  const dns = probeDnsmasq(read.settings, peerStates, ctx);
  printSetup(install, storage, dns, ctx, paint);

  const caddyResults: Result[] =
    install.kind === "unknown"
      ? [
          {
            state: "red",
            label: "devsite knows this machine's Caddy install",
            detail: install.why,
            fix: unknownFix(ctx),
          },
        ]
      : await caddyChecks(install, storage ?? (await findStorage(install, ctx)), ctx, {
          cert: certTarget(node),
          runManual: read.settings.caddy.run === "manual",
          jsonFix: initPrintsJson(install, read.settings) ? JSON_FIX : undefined,
        });
  printSection("Caddy", caddyResults, paint, ctx);
  results.push(...caddyResults);

  const tailscale = tailscaleChecks(dns.tailscale, peerStates, ctx);
  if (tailscale.length > 0) {
    printSection("Tailscale", tailscale, paint, ctx);
    results.push(...tailscale);
  }
  if (dns.checks.length > 0) {
    printSection("dnsmasq", dns.checks, paint, ctx);
    results.push(...dns.checks);
  }
  const listener = node.ok ? node.status.tailnetListeners?.[0]?.address : undefined;
  const peerPort = listener === undefined ? NODE_PORT : portOf(listener);
  const peers = node.ok
    ? peerChecks(peerStates, peerPort, osFallbackPortOf(node.status, peerPort))
    : [];
  if (peers.length > 0) {
    printSection("Other machines", peers, paint, ctx);
    results.push(...peers);
  }
  let projects: RepoProject[] = [];
  let invalid: string | null = null;
  try {
    projects = discoverProjects(ctx.cwd);
  } catch (err) {
    invalid = err instanceof Error ? err.message : String(err);
  }
  const namesLabel = "every devSite name of this repo is valid and used by one project only";
  if (invalid !== null) {
    const bad: Result = {
      state: "red",
      label: namesLabel,
      detail: invalid,
      fix: "edit that devSite.name",
    };
    results.push(bad);
    printSection(`This repo (${ctx.cwd})`, [bad], paint, ctx);
  } else if (projects.length === 0) {
    ctx.stdout.write(`\nSkipped the checks of this repo: no package.json#devSite in ${ctx.cwd}.\n`);
  } else {
    const repoResults: Result[] = [
      { state: "green", label: namesLabel },
      ...repoChecks(projects, node, ctx.cwd),
    ];
    results.push(...repoResults);
    printSection(`This repo (${ctx.cwd})`, repoResults, paint, ctx);
  }

  const red = results.filter((r) => r.state === "red").length;
  ctx.stdout.write(
    red === 0
      ? `\n${paint(GREEN, "Every check is green.")}\n`
      : `\n${paint(RED, `${plural(red, "check", "checks")} red.`)}\n`,
  );
  return red === 0 ? 0 : 1;
}
