// The checks of this machine's Caddy that init and doctor share: doctor prints them, init plans a fix for each red one that carries a repair.
import { X509Certificate } from "node:crypto";
import { existsSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import pkg from "../package.json";
import { adminBase, caddy } from "./caddy-admin";
import type { CliContext } from "./context";
import { appPath, type NodeAnswer, nodeAddress, runsFromApp, signedByDevsite } from "./devsite-app";
import { sourcesGuardLetsIn } from "./guard.mjs";
import { describeKind, type KnownInstall } from "./install";
import { BOLD, DIM, exec, GREEN, type Paint, RED } from "./io";
import { type PeerState, PROTOCOL, TAILNET_REFRESH_MS, type TailnetListener } from "./node-api";
import { nodeLog } from "./paths";
import { manualNote } from "./settings";
import { caRootFile, type Storage } from "./storage";
import { isOlder } from "./version";

export const INIT = "run `bunx devsite init`";

// What init does about a check that is not green. A check with no repair is one init only reports.
export type Repair =
  | "install"
  | "start"
  | "load"
  | "trust"
  | "run-dnsmasq"
  | "tailscale-secret"
  | "limit-secret"
  | "node"
  | "unblock-node"
  | "write";

export type Result =
  | { state: "green"; label: string; detail?: string; repair?: Repair }
  | { state: "red"; label: string; detail?: string; fix: string; repair?: Repair }
  | { state: "skipped"; label: string; detail: string; repair?: Repair };

export type CaddyRoute = {
  match?: { host?: string[] }[];
  handle?: { handler?: string }[];
  terminal?: boolean;
};
export type Servers = Record<string, { routes?: CaddyRoute[] }>;

export async function readServers(): Promise<
  { ok: true; servers: Servers } | { ok: false; why: string }
> {
  try {
    const res = await caddy("/config/apps/http/servers", { signal: AbortSignal.timeout(2000) });
    if (!res.ok) return { ok: false, why: `HTTP ${res.status} for its HTTP servers` };
    return { ok: true, servers: ((await res.json()) ?? {}) as Servers };
  } catch {
    return { ok: false, why: "no answer" };
  }
}

// Caddy's host matcher (modules/caddyhttp/matchers.go): each `*` stands for one label in any position, and the label counts must be equal. A match set with no host matcher matches every host.
function matchesHost(route: CaddyRoute, host: string): boolean {
  if (route.match === undefined || route.match.length === 0) return true;
  const labels = host.split(".");
  return route.match.some((m) => {
    if (m.host === undefined) return true;
    return m.host.some((p) => {
      const pattern = p.toLowerCase().split(".");
      return (
        pattern.length === labels.length && pattern.every((l, i) => l === "*" || l === labels[i])
      );
    });
  });
}

function describeRoute(route: CaddyRoute): string {
  const hosts = (route.match ?? []).flatMap((m) => m.host ?? []);
  return hosts.length > 0 ? hosts.join(", ") : "every host";
}

// The route init writes for every devsite name: the first route that names both.
const NODE_ROUTE_HOSTS = ["*.internal", "*.localhost"];
// A name no project uses, for the routes that come before devsite's.
const PROBE_HOSTS = ["devsite-check.internal", "devsite-check.localhost"];

export function findNodeRoute(servers: Servers): { server: string; index: number } | null {
  for (const [server, srv] of Object.entries(servers)) {
    const index = (srv.routes ?? []).findIndex((r) =>
      (r.match ?? []).some((m) => NODE_ROUTE_HOSTS.every((h) => (m.host ?? []).includes(h))),
    );
    if (index !== -1) return { server, index };
  }
  return null;
}

function routeChecks(servers: Servers): Result[] {
  const routeLabel = "Caddy has devsite's route for *.internal and *.localhost";
  const found = findNodeRoute(servers);
  if (found === null) {
    return [
      {
        state: "red",
        label: routeLabel,
        detail: "no route names *.internal and *.localhost",
        fix: INIT,
        repair: "load",
      },
    ];
  }
  const routes = servers[found.server]?.routes ?? [];
  const route = routes[found.index] as CaddyRoute;
  const guardLabel = "devsite's route starts with the LAN guard";
  const letsIn = sourcesGuardLetsIn(route);
  const guardFault =
    letsIn === null ? "the guard is missing" : `the guard lets ${letsIn.join(", ")} in`;
  const results: Result[] = [
    { state: "green", label: routeLabel, repair: "load" },
    letsIn?.length === 0
      ? { state: "green", label: guardLabel, repair: "load" }
      : {
          state: "red",
          label: guardLabel,
          detail: `${guardFault}, so the LAN reaches the dev servers`,
          fix: INIT,
          repair: "load",
        },
  ];
  const shadowLabel = "no route before devsite's takes its names";
  const before = routes
    .slice(0, found.index)
    .findIndex((r) => PROBE_HOSTS.some((h) => matchesHost(r, h)));
  const shadow = routes[before];
  results.push(
    shadow === undefined
      ? { state: "green", label: shadowLabel, repair: "load" }
      : {
          state: "red",
          label: shadowLabel,
          detail: `route ${before} of server ${found.server} (${describeRoute(shadow)}) comes first`,
          fix: "delete that route from Caddy's config: a site block in your Caddyfile, or a route another tool added at runtime",
        },
  );
  return results;
}

function pemCerts(text: string): X509Certificate[] {
  const pems = text.match(/-----BEGIN CERTIFICATE-----[\s\S]+?-----END CERTIFICATE-----/g) ?? [];
  return pems.map((p) => new X509Certificate(p));
}

// Each served certificate is signed by the next one, and the last by the root in Caddy's storage.
function chainsTo(served: X509Certificate[], root: X509Certificate): boolean {
  if (served.length === 0) return false;
  for (let i = 0; i < served.length - 1; i++) {
    const next = served[i + 1] as X509Certificate;
    if (!(served[i] as X509Certificate).verify(next.publicKey)) return false;
  }
  const last = served[served.length - 1] as X509Certificate;
  return last.fingerprint256 === root.fingerprint256 || last.verify(root.publicKey);
}

export const chainLabel = "the served certificate chains to the CA in Caddy's storage";
const trustLabel = "that CA is trusted in the keychain";

// The name the certificate checks open: Caddy signs a certificate at a name's first TLS handshake, only for a project the node knows, and makes its CA for the first one.
export type CertTarget = { host: string } | { skip: string };

export function certTarget(node: NodeAnswer): CertTarget {
  if (!node.ok) return { skip: "the devsite node does not answer" };
  const name = Object.keys(node.status.projects).sort()[0];
  return name === undefined
    ? { skip: "no project has run on this machine yet" }
    : { host: `${name}.internal` };
}

async function certChecks(
  target: CertTarget,
  storage: Storage,
  ctx: CliContext,
  adminUp: boolean,
): Promise<Result[]> {
  // doctor writes nothing that outlives the run, so the admin API's root goes to a temp file the check deletes.
  const temp = join(tmpdir(), `devsite-caddy-root-${process.pid}.crt`);
  try {
    const rootCrt = await caRootFile(storage, temp);
    // The trust of the root needs no served certificate, so it is checked with none.
    if ("skip" in target) {
      return [
        { state: "skipped", label: chainLabel, detail: target.skip },
        trustCheck(rootCrt, storage, ctx, target.skip),
      ];
    }
    return await certChecksOf(target.host, rootCrt, storage, ctx, adminUp);
  } finally {
    rmSync(temp, { force: true });
  }
}

// A machine with no CA yet still needs the trust step: `caddy trust` makes the CA.
function trustCheck(
  rootCrt: string | null,
  storage: Storage,
  ctx: CliContext,
  noRoot: string,
): Result {
  if (rootCrt === null || !existsSync(rootCrt)) {
    return { state: "skipped", label: trustLabel, detail: noRoot, repair: "trust" };
  }
  // verify-cert reads the keychain's trust settings and needs no sudo: exit 0 means trusted.
  const trusted = exec("security", ["verify-cert", "-c", rootCrt, "-p", "ssl"], ctx, true);
  const where = storage.root === null ? "the CA Caddy's admin API gives" : rootCrt;
  return trusted.status === 0
    ? { state: "green", label: trustLabel, detail: where }
    : { state: "red", label: trustLabel, detail: where, fix: INIT, repair: "trust" };
}

async function certChecksOf(
  host: string,
  rootCrt: string | null,
  storage: Storage,
  ctx: CliContext,
  adminUp: boolean,
): Promise<Result[]> {
  if (rootCrt === null) {
    const detail = `devsite cannot read ${storage.source}, and Caddy's admin API gives no CA`;
    return [
      { state: "skipped", label: chainLabel, detail },
      { state: "skipped", label: trustLabel, detail },
    ];
  }
  if (!existsSync(rootCrt)) {
    return [
      { state: "red", label: chainLabel, detail: `no CA at ${rootCrt}`, fix: INIT, repair: "load" },
      { state: "skipped", label: trustLabel, detail: "no CA to check", repair: "trust" },
    ];
  }
  // The three red chain results below mean the running Caddy does not use this storage; a load of the Caddyfile switches it there.
  const root = new X509Certificate(readFileSync(rootCrt));
  // To 127.0.0.1 with the host as SNI, so the check needs no DNS. stdin is closed, so s_client ends after the handshake.
  const r = exec(
    "openssl",
    ["s_client", "-connect", "127.0.0.1:443", "-servername", host, "-showcerts"],
    ctx,
    true,
  );
  let served: X509Certificate[] = [];
  try {
    served = pemCerts(r.outRaw);
  } catch {}
  const results: Result[] = [];
  // With the admin API down, an empty 443 says only what the admin API check already said, and a load cannot fix it.
  if (served.length === 0 && !adminUp) {
    results.push({
      state: "skipped",
      label: chainLabel,
      detail: "Caddy's admin API does not answer",
    });
  } else if (served.length === 0) {
    results.push({
      state: "red",
      label: chainLabel,
      detail: `no certificate served for ${host} on 127.0.0.1:443`,
      fix: INIT,
      repair: "load",
    });
  } else if (chainsTo(served, root)) {
    results.push({ state: "green", label: chainLabel, detail: host, repair: "load" });
  } else {
    results.push({
      state: "red",
      label: chainLabel,
      detail: `${host} is served a certificate from another CA`,
      fix: INIT,
      repair: "load",
    });
  }
  results.push(trustCheck(rootCrt, storage, ctx, "no CA to check"));
  return results;
}

// Who starts a Caddy whose admin API is down: init, for a Homebrew Caddy that does not run; the user, for a Caddy that runs (its admin API sits elsewhere or is off), one of a kind devsite does not know, or one the caddy.run setting hands over.
function adminDown(install: KnownInstall, why: string, runManual: boolean): Result {
  const label = "Caddy's admin API answers";
  if (install.running !== null) {
    return {
      state: "red",
      label,
      detail: `${why} at ${adminBase()}, but Caddy runs (pid ${install.running.pid})`,
      fix: `make Caddy's admin API listen on ${adminBase()}: the admin option in ${install.config ?? "Caddy's config"}`,
    };
  }
  if (install.kind !== "homebrew") {
    return { state: "red", label, detail: why, fix: "start Caddy the way you run it" };
  }
  const fix = !runManual
    ? INIT
    : `start Caddy the way you run it, with its admin API on ${adminBase()}; ${manualNote("caddy.run")}, so init does not start Caddy`;
  return { state: "red", label, detail: why, fix, repair: "start" };
}

function installCheck(install: KnownInstall): Result {
  const label = "Caddy is installed";
  if (install.installed) {
    const detail = describeKind(install);
    return { state: "green", label, detail };
  }
  return {
    state: "red",
    label,
    detail: `Homebrew has no caddy formula at ${install.prefix}`,
    fix: INIT,
    repair: "install",
  };
}

// cert: the name the certificate checks open, or why they are skipped. runManual: as for adminDown. jsonFix: the fix of a check a load would fix, for a Caddy that init prints devsite's JSON for in place of a load.
export async function caddyChecks(
  install: KnownInstall,
  storage: Storage,
  ctx: CliContext,
  { cert, runManual = false, jsonFix }: { cert: CertTarget; runManual?: boolean; jsonFix?: string },
): Promise<Result[]> {
  const results: Result[] = [installCheck(install)];
  const admin = await readServers();
  if (admin.ok) {
    results.push({ state: "green", label: "Caddy's admin API answers" });
    results.push(...routeChecks(admin.servers));
  } else {
    results.push(adminDown(install, admin.why, runManual));
    results.push({ state: "skipped", label: "devsite's route", detail: "it needs the admin API" });
  }
  results.push(...(await certChecks(cert, storage, ctx, admin.ok)));
  if (jsonFix === undefined) return results;
  return results.map((r) =>
    r.state === "red" && r.repair === "load" ? { ...r, fix: jsonFix } : r,
  );
}

export const JSON_FIX = `${INIT}, then add the JSON it prints to your Caddy config`;
// init prints that JSON below its checks.
export const JSON_FIX_IN_INIT =
  "add the JSON below to your Caddy config, then run `bunx devsite doctor`";

export function printSection(heading: string, results: Result[], paint: Paint, ctx: CliContext) {
  ctx.stdout.write(`\n${paint(BOLD, heading)}\n`);
  for (const r of results) {
    const mark =
      r.state === "green" ? paint(GREEN, "✓") : r.state === "red" ? paint(RED, "✗") : "–";
    const detail = r.detail === undefined ? "" : paint(DIM, ` — ${r.detail}`);
    ctx.stdout.write(`  ${mark} ${r.label}${detail}\n`);
    if (r.state === "red") ctx.stdout.write(`      fix: ${r.fix}\n`);
  }
}

// The node checks doctor runs first (ADR 0005). A project whose devsite is newer than the node may need what the node lacks.
export function nodeChecks(node: NodeAnswer, ctx: CliContext): Result[] {
  const label = `the devsite node answers on ${nodeAddress()}`;
  if (!node.ok) {
    return [
      {
        state: "red",
        label,
        detail: node.why,
        fix: `${INIT}; the devsite node's log is ${nodeLog(ctx.env)}`,
        repair: "node",
      },
    ];
  }
  const versionLabel = `the devsite node runs devsite ${pkg.version} or newer`;
  const results: Result[] = [
    { state: "green", label, detail: `devsite ${node.status.version}, pid ${node.status.pid}` },
    isOlder(node.status.version, pkg.version)
      ? {
          state: "red",
          label: versionLabel,
          detail: `it runs ${node.status.version}`,
          fix: INIT,
          repair: "node",
        }
      : { state: "green", label: versionLabel },
    appCheck(node.status.runtime, ctx),
  ];
  const runtime = node.status.runtime;
  if (runtime !== undefined && node.status.answersOnTailnet === false) {
    results.push(...firewallChecks(runtime, ctx));
  }
  const newer = Object.entries(node.status.projects).filter(
    ([, p]) => p.devsiteVersion !== "" && isOlder(node.status.version, p.devsiteVersion),
  );
  const projectsLabel = "no project runs a devsite newer than the devsite node";
  results.push(
    newer.length === 0
      ? { state: "green", label: projectsLabel }
      : {
          state: "red",
          label: projectsLabel,
          detail: newer.map(([name, p]) => `${name} runs ${p.devsiteVersion}`).join(", "),
          fix: `${INIT} in ${newer[0]?.[1].folder}, so init installs its newer devsite`,
        },
  );
  return results;
}

// The app holds the node's identity: macOS names devsite in Login Items, and only the signed app reads the Tailscale secret with no prompt (#180).
function appCheck(runtime: string | undefined, ctx: CliContext): Result {
  const label = "the devsite node runs from devsite.app, signed by devsite";
  const app = appPath(ctx);
  if (!runsFromApp(runtime, ctx)) {
    return {
      state: "red",
      label,
      detail: `it runs from ${runtime ?? "an older devsite"}`,
      fix: INIT,
      repair: "node",
    };
  }
  return signedByDevsite(app, ctx)
    ? { state: "green", label }
    : {
        state: "red",
        label,
        detail: `${app} is not signed by devsite's Team ID`,
        fix: INIT,
        repair: "node",
      };
}

export const SOCKETFILTERFW = "/usr/libexec/ApplicationFirewall/socketfilterfw";

// The macOS firewall lists a program it blocks as "Block incoming connections". A Homebrew update of node gives the runtime a new path, which the firewall lists that way when nobody answers its prompt, as under launchd (#126). The node then still answers on 127.0.0.1, and no other machine reaches it. A path the firewall does not list reads as permitted, and so does a signed runtime the firewall lets through while it lists it as blocked, which is why the check also needs the failed call.
function firewallChecks(runtime: string, ctx: CliContext): Result[] {
  const on = exec(SOCKETFILTERFW, ["--getglobalstate"], ctx, true);
  if (on.status !== 0 || !on.out.includes("enabled")) return [];
  const label = "the macOS firewall lets other machines reach the devsite node";
  const app = exec(SOCKETFILTERFW, ["--getappblocked", runtime], ctx, true);
  return [
    app.out.includes("is blocked")
      ? { state: "red", label, detail: `it blocks ${runtime}`, fix: INIT, repair: "unblock-node" }
      : { state: "green", label },
  ];
}

// A string the shell passes as one argument, as it prints in a command to copy.
const shellArg = (s: string) => `'${s.replaceAll("'", `'\\''`)}'`;

// A machine whose node is refused or times out runs no devsite, has its node stopped, or sleeps: none is a fault, so it gets no check. peerPort: the peer port every machine shares; an older node names no port for a machine. osFallbackPort: this machine's Tailscale name and the fallback port the OS gave its node, which a machine with another program at its ports cannot be told (#171).
export function peerChecks(
  peers: PeerState[],
  peerPort: number,
  osFallbackPort?: { machine: string; port: number },
): Result[] {
  return peers.flatMap((p): Result[] => {
    const label = `the devsite node on ${p.machine} speaks this node's protocol`;
    const port = p.port ?? peerPort;
    switch (p.state) {
      case "refused":
      case "timeout":
        return [];
      case "same-protocol":
        return [{ state: "green", label, detail: `reached on port ${port}` }];
      case "not-a-node":
        return [
          {
            state: "red",
            label: `the devsite node on ${p.machine} answers on port ${port}`,
            detail: "another program answers there",
            fix:
              osFallbackPort === undefined || !p.programOnUpMachine
                ? `run \`bunx devsite doctor\` on ${p.machine}: it names the program`
                : `another program holds ports ${peerPort}-${peerPort + 4} on this machine too, so the devsite node listens on port ${osFallbackPort.port}: run \`bunx devsite init --peer-port ${shellArg(`${osFallbackPort.machine}=${osFallbackPort.port}`)}\` on ${p.machine}`,
          },
        ];
      case "blocked":
        return [
          {
            state: "red",
            label: `the devsite node on ${p.machine} answers on port ${port}`,
            detail: `${p.machine} is up, but no call reaches its node`,
            fix: `a firewall or a Tailscale access rule blocks the port: run \`bunx devsite doctor\` on ${p.machine}, which names a macOS firewall block, or allow TCP ports ${peerPort}-${peerPort + 4}${port > peerPort + 4 || port < peerPort ? ` and ${port}` : ""} between your machines in Tailscale's access rules`,
          },
        ];
      case "denied":
        return [
          {
            state: "red",
            label: `the devsite node on ${p.machine} accepts this machine's calls`,
            detail: "its Tailscale names another user for this machine",
            fix: "log in both machines to one Tailscale user",
          },
        ];
      default:
        return [
          {
            state: "red",
            label,
            detail: `it speaks protocol ${p.protocol ?? "unknown"}, this node ${PROTOCOL}`,
            fix:
              p.protocol !== null && p.protocol > PROTOCOL
                ? `update devsite on this machine: ${INIT}`
                : `update devsite on ${p.machine}`,
          },
        ];
    }
  });
}

export const portOf = (address: string) => Number(address.slice(address.lastIndexOf(":") + 1));

// The program lsof names as listening on a port: its command, and its command with its pid for the detail line.
function holderOf(port: number, ctx: CliContext): { name: string; command: string } | null {
  const r = exec("lsof", ["-nP", `-iTCP:${port}`, "-sTCP:LISTEN", "-Fpc"], ctx, true);
  const pid = r.out.match(/^p(\d+)$/m)?.[1];
  const command = r.out.match(/^c(.+)$/m)?.[1];
  return pid === undefined || command === undefined
    ? null
    : { name: `${command} (pid ${pid})`, command };
}

// The other machines reach this node only on its Tailscale IPs; while another program holds the port there, they reach it on a fallback port if one was free, and the node takes the port at its next refresh once it is free.
export function tailnetListenerChecks(listeners: TailnetListener[], ctx: CliContext): Result[] {
  return listeners.map((l): Result => {
    const label = `the devsite node listens for other machines on ${l.address}`;
    if (l.error === undefined) return { state: "green", label };
    const port = portOf(l.address);
    const holder = l.error === "EADDRINUSE" ? holderOf(port, ctx) : null;
    const meanwhile =
      l.fallback === undefined
        ? ""
        : `; the other machines reach the node on ${l.fallback} meanwhile`;
    return holder === null
      ? {
          state: "red",
          label,
          detail: `the listen failed (${l.error})${meanwhile}`,
          fix: `\`lsof -nP -iTCP:${port} -sTCP:LISTEN\` names the program that holds the port; stop it, and the devsite node takes the port within ${TAILNET_REFRESH_MS / 1000} s`,
        }
      : {
          state: "red",
          label,
          detail: `${holder.name} holds the port${meanwhile}`,
          fix: `stop ${holder.command}; the devsite node takes the port within ${TAILNET_REFRESH_MS / 1000} s`,
        };
  });
}
