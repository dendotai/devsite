// `devsite doctor` scenarios, one per check, green and red: run(["doctor"]) over a scratch Caddy dir, a scripted runner (openssl s_client, security), a local mock of Caddy's admin API, and a real node.

import { expect, test } from "bun:test";
import { mkdirSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { dirname, join } from "node:path";
import pkg from "../package.json";
import { peerChecks, SOCKETFILTERFW } from "../src/checks";
import {
  type CommandCall,
  cli,
  MISSING,
  makeApp,
  makeEmptyRepo,
  makeIo,
  makeRepo,
  makeSystemRoot,
  runAndRecordScenario,
  STORED_SECRET_ATTRS,
  scriptedRunner,
} from "./helpers";
import {
  blockSelfCall,
  HOST,
  type Machine,
  mockAdmin,
  nodeRoute,
  pki,
  servedWhileUp,
  setUpMachine,
  snapshot,
  useMachine,
  useNodeWith,
} from "./machine";
import { register, startTestNode, testNodeProgram, useNodes } from "./node-helpers";
import {
  blockPorts,
  freePort,
  holdAllPorts,
  OTHER_MACHINE,
  savedState,
  statusJson,
  THIS_MACHINE,
  twoMachines,
} from "./two-machines";

useMachine();
useNodes();

const TAILSCALE_APP = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";

// lsof: the `-F pc` lines lsof prints for the program holding a port.
// secret: whether the login Keychain holds the Tailscale secret.
// firewallBlocks: the macOS firewall is on and blocks the node's runtime.
type Answers = {
  served?: string;
  trusted?: boolean;
  secret?: boolean;
  lsof?: string;
  firewallBlocks?: boolean;
};

function runner(a: Answers = {}) {
  return scriptedRunner((c: CommandCall) => {
    if (c.cmd === "openssl" && c.args[0] === "s_client")
      return servedWhileUp(a.served ?? pki.served);
    if (c.cmd === "security" && c.args[0] === "find-generic-password") {
      return a.secret === false ? { status: 1 } : { stdout: STORED_SECRET_ATTRS };
    }
    if (c.cmd === "security") return { status: a.trusted === false ? 1 : 0 };
    if (/(?:^|\/)tailscale$/i.test(c.cmd)) return MISSING;
    if (c.cmd === "lsof" && a.lsof !== undefined) return { stdout: a.lsof };
    if (c.cmd === SOCKETFILTERFW && a.firewallBlocks) {
      if (c.args[0] === "--getglobalstate") return { stdout: "Firewall is enabled. (State = 1)" };
      return { stdout: `Incoming connection to ${c.args[1]} is blocked ` };
    }
    return { status: 1 };
  });
}

type NodeProjects = Parameters<typeof useNodeWith>[0];

// node: the projects the node knows; by default the repo's web, registered from its folder as `bun dev` does. false: no node answers.
async function doctor(
  m: Machine,
  opts: {
    cwd?: string;
    answers?: Answers;
    node?: NodeProjects | false;
    env?: Record<string, string>;
  } = {},
): Promise<{ status: number; stdout: string; stderr: string; calls: CommandCall[] }> {
  const cwd = opts.cwd ?? makeRepo();
  if (opts.node !== false) {
    await useNodeWith(opts.node ?? { web: { folder: join(cwd, "apps", "web") } });
  }
  const { runCommand, calls } = runner(opts.answers);
  const r = await cli(["doctor"], { cwd, caddyfile: m.caddyfile, runCommand, env: opts.env });
  return { ...r, calls };
}

// --- every check green ---

test("a node that does not run from devsite.app is red, with init as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const systemRoot = makeSystemRoot();
  const app = join(systemRoot, "Applications", "devsite.app");
  await useNodeWith({ web: { folder: join(makeRepo(), "apps", "web") } });
  const { runCommand } = runner();
  const r = await cli(["doctor"], {
    caddyfile: m.caddyfile,
    runCommand,
    app: false,
    env: { DEVSITE_SYSTEM_ROOT: systemRoot },
  });
  expect(r.stdout).toContain(
    `✗ the devsite node runs from devsite.app, signed by devsite — it runs from ${testNodeProgram()}\n      fix: run \`bunx devsite init\``,
  );
  expect(r.stdout).toContain(`devsite.app: ${app} (not installed)`);
  expect(r.status).toBe(1);
});

test("an app that devsite's Team ID did not sign is red, with init as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const systemRoot = makeSystemRoot();
  await useNodeWith({ web: { folder: join(makeRepo(), "apps", "web") } });
  const { runCommand } = runner();
  const r = await cli(["doctor"], {
    caddyfile: m.caddyfile,
    runCommand,
    signed: () => false,
    env: { DEVSITE_SYSTEM_ROOT: systemRoot },
  });
  expect(r.stdout).toContain(
    `✗ the devsite node runs from devsite.app, signed by devsite — ${join(systemRoot, "Applications", "devsite.app")} is not signed by devsite's Team ID\n      fix: run \`bunx devsite init\``,
  );
  expect(r.status).toBe(1);
});

test("a macOS firewall that blocks the node's runtime is red, with init as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const unblock = await blockSelfCall();
  let r: Awaited<ReturnType<typeof doctor>>;
  try {
    r = await doctor(setUpMachine(), { answers: { firewallBlocks: true } });
  } finally {
    await unblock();
  }
  expect(r.stdout).toContain(
    `✗ the macOS firewall lets other machines reach the devsite node — it blocks ${testNodeProgram()}`,
  );
  expect(r.stdout).toContain("fix: run `bunx devsite init`");
  expect(r.status).toBe(1);
});

test("a set-up machine: every check is green, exit 0, nothing written, no sudo @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const before = snapshot(m.dir);
  const r = await doctor(m);
  expect(r.stdout).toContain(`Caddy: Homebrew at ${m.prefix}`);
  expect(r.stdout).toContain(`Caddy config: ${m.caddyfile} (the running Caddy's --config)`);
  expect(r.stdout).toContain(`devsite's Caddy config: ${join(m.dir, "devsite.d")}`);
  expect(r.stdout).toContain(`Caddy log: ${join(m.prefix, "var", "log", "caddy.log")}`);
  expect(r.stdout).toContain("Service manager: brew services");
  expect(r.stdout).toContain("Runs as: you (the running Caddy)");
  expect(r.stdout).toContain(
    `Caddy storage: ${join(m.dir, "storage")} (the Caddyfile's storage line)`,
  );
  expect(r.stdout).toContain(
    `devsite node log: ${join(m.home, "Library", "Logs", "devsite", "node.log")}`,
  );
  expect(r.stdout).toContain(
    "Tailscale secret: login Keychain, service devsite, account tailscale-oauth-client-secret\n",
  );
  expect(r.stdout).toContain(
    `Caddyfile backups: ${m.caddyfile}.pre-devsite (not written), ${m.caddyfile}.bak (not written)`,
  );
  expect(r.stdout).toContain(
    `devsite's settings: ${join(m.home, "Library", "Application Support", "devsite", "config.json")}`,
  );
  expect(r.stdout).toContain("✓ the devsite node answers on 127.0.0.1:47380");
  expect(r.stdout).toContain(`✓ the devsite node runs devsite ${pkg.version} or newer`);
  expect(r.stdout).toContain("✓ no project runs a devsite newer than the devsite node");
  expect(r.stdout).toContain(`✓ Caddy is installed — Homebrew at ${m.prefix}`);
  expect(r.stdout).toContain("✓ Caddy's admin API answers");
  expect(r.stdout).toContain("✓ Caddy has devsite's route for *.internal and *.localhost");
  expect(r.stdout).toContain("✓ devsite's route starts with the LAN guard");
  expect(r.stdout).toContain("✓ no route before devsite's takes its names");
  expect(r.stdout).toContain("✓ the served certificate chains to the CA in Caddy's storage");
  expect(r.stdout).toContain("✓ that CA is trusted in the keychain");
  expect(r.stdout).toContain(
    "✓ every devSite name of this repo is valid and used by one project only",
  );
  expect(r.stdout).toContain("✓ web is used by this repo only");
  expect(r.stdout).toContain("Every check is green.");
  expect(r.stdout).not.toContain("✗");
  expect(r.status).toBe(0);
  expect(snapshot(m.dir)).toEqual(before);
  expect(r.calls.map((c) => c.cmd)).toEqual([
    "ps",
    "brew",
    "tailscale",
    TAILSCALE_APP,
    "security",
    "openssl",
    "security",
  ]);
  // The Setup section's Tailscale secret line reads the item's attributes, never the secret.
  expect(r.calls.find((c) => c.cmd === "security")?.args).toEqual([
    "find-generic-password",
    "-s",
    "devsite",
    "-a",
    "tailscale-oauth-client-secret",
  ]);
  // The certificate check connects to this machine with the host as SNI, so it needs no DNS.
  expect(r.calls.find((c) => c.cmd === "openssl")?.args).toEqual([
    "s_client",
    "-connect",
    "127.0.0.1:443",
    "-servername",
    HOST,
    "-showcerts",
  ]);
  expect(r.calls.filter((c) => c.cmd === "security").at(-1)?.args).toEqual([
    "verify-cert",
    "-c",
    join(m.dir, "storage", "pki", "authorities", "local", "root.crt"),
    "-p",
    "ssl",
  ]);
});

test("a Caddyfile with no storage line and Caddy stopped: the Setup section names the data dir brew services gives Caddy @devsite-node", async () => {
  const m = setUpMachine();
  writeFileSync(m.caddyfile, "import devsite.d/*.caddy # devsite\n");
  const r = await doctor(m);
  expect(r.stdout).toContain(
    `Caddy storage: ${join(m.prefix, "var", "lib", "caddy")} (the data dir \`brew services\` gives Caddy)`,
  );
});

test("the Setup section names every place devsite writes, written or not, and never turns a check red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const systemRoot = makeSystemRoot();
  const root = join(systemRoot, "Library", "Application Support", "devsite");
  const daemon = join(systemRoot, "Library", "LaunchDaemons", "ai.den.devsite.dnsmasq.plist");
  const env = { DEVSITE_SYSTEM_ROOT: systemRoot };

  const none = await doctor(m, { env, answers: { secret: false } });
  expect(none.stdout).toContain(
    `devsite.app: ${join(systemRoot, "Applications", "devsite.app")}\n`,
  );
  expect(none.stdout).toContain(
    `devsite's root files: ${join(root, "dnsmasq.conf")} (not written), ${join(root, "dnsmasq-watcher.zsh")} (not written)`,
  );
  expect(none.stdout).toContain(`devsite's dnsmasq LaunchDaemon: ${daemon} (not written)`);
  expect(none.stdout).toContain(
    "Tailscale secret: login Keychain, service devsite, account tailscale-oauth-client-secret (not stored)",
  );
  expect(none.stdout).toContain("Every check is green.");
  expect(none.status).toBe(0);

  for (const f of [daemon, join(root, "dnsmasq.conf"), join(root, "dnsmasq-watcher.zsh")]) {
    mkdirSync(dirname(f), { recursive: true });
    writeFileSync(f, "");
  }
  writeFileSync(`${m.caddyfile}.pre-devsite`, "");
  writeFileSync(`${m.caddyfile}.bak`, "");
  const all = await doctor(m, { env });
  expect(all.stdout).toContain(
    `devsite's root files: ${join(root, "dnsmasq.conf")}, ${join(root, "dnsmasq-watcher.zsh")}\n`,
  );
  expect(all.stdout).toContain(`devsite's dnsmasq LaunchDaemon: ${daemon}\n`);
  expect(all.stdout).toContain(
    `Caddyfile backups: ${m.caddyfile}.pre-devsite, ${m.caddyfile}.bak\n`,
  );
  expect(all.stdout).toContain("Every check is green.");
  expect(all.status).toBe(0);
});

// --- the Caddy checks, red ---

test("the admin API does not answer: red with its fix, and the route and served-certificate checks are skipped @devsite-node", async () => {
  // The suites' default admin address (tests/setup.ts) has no listener.
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain("✗ Caddy's admin API answers — no answer");
  expect(r.stdout).toContain("fix: run `bunx devsite init`");
  expect(r.stdout).toContain("– devsite's route — it needs the admin API");
  expect(r.stdout).toContain(
    "– the served certificate chains to the CA in Caddy's storage — Caddy's admin API does not answer",
  );
  expect(r.stdout).toContain("1 check red.");
  expect(r.status).toBe(1);
});

test("no route names *.internal: red @devsite-node", async () => {
  await mockAdmin([]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain(
    "✗ Caddy has devsite's route for *.internal and *.localhost — no route names *.internal and *.localhost",
  );
  expect(r.status).toBe(1);
});

test("a route without the LAN guard: red @devsite-node", async () => {
  await mockAdmin([
    {
      match: [{ host: ["*.internal", "*.localhost"] }],
      handle: [{ handler: "reverse_proxy", upstreams: [{ dial: "127.0.0.1:47380" }] }],
      terminal: true,
    },
  ]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain(
    "✗ devsite's route starts with the LAN guard — the guard is missing, so the LAN reaches the dev servers",
  );
  expect(r.status).toBe(1);
});

test("a route before devsite's that takes every .localhost name: red, naming that route @devsite-node", async () => {
  await mockAdmin([
    { match: [{ host: ["*.localhost"] }], handle: [], terminal: true },
    nodeRoute(),
  ]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain(
    "✗ no route before devsite's takes its names — route 0 of server srv0 (*.localhost) comes first",
  );
  expect(r.stdout).toContain("fix: delete that route from Caddy's config");
  expect(r.status).toBe(1);
});

test("routes before devsite's for names of the user's own: green @devsite-node", async () => {
  await mockAdmin([
    { match: [{ host: ["muxa.internal", "*.api.internal"] }], handle: [], terminal: true },
    nodeRoute(),
  ]);
  const r = await doctor(setUpMachine());
  // `*.api.internal` stands for two labels, so it takes no devsite name.
  expect(r.stdout).toContain("✓ no route before devsite's takes its names");
  expect(r.status).toBe(0);
});

test("a route with no host matcher before the devsite host matches every host: red @devsite-node", async () => {
  await mockAdmin([{ handle: [], terminal: true }, nodeRoute()]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain("route 0 of server srv0 (every host) comes first");
  expect(r.status).toBe(1);
});

test("the served certificate comes from another CA: red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine({ root: pki.otherRoot }));
  expect(r.stdout).toContain(
    `✗ the served certificate chains to the CA in Caddy's storage — ${HOST} is served a certificate from another CA`,
  );
  expect(r.status).toBe(1);
});

test("no certificate is served: red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine(), { answers: { served: "" } });
  expect(r.stdout).toContain(`no certificate served for ${HOST} on 127.0.0.1:443`);
  expect(r.status).toBe(1);
});

test("no CA in Caddy's storage: red, and the trust check is skipped @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine({ root: null }));
  expect(r.stdout).toContain(
    "✗ the served certificate chains to the CA in Caddy's storage — no CA at",
  );
  expect(r.stdout).toContain("– that CA is trusted in the keychain — no CA to check");
  expect(r.calls.map((c) => c.cmd)).toEqual(["ps", "brew", "tailscale", TAILSCALE_APP, "security"]);
  expect(r.status).toBe(1);
});

test("the CA is not trusted in the keychain: red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine(), { answers: { trusted: false } });
  expect(r.stdout).toContain("✗ that CA is trusted in the keychain");
  expect(r.status).toBe(1);
});

// --- the checks of this repo ---

test("a project in another repo uses the same name: red, naming its folder @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine(), { node: { web: { folder: "/Users/me/Projects/shop" } } });
  expect(r.stdout).toContain(
    "✗ web is used by this repo only — the project in /Users/me/Projects/shop uses it too",
  );
  expect(r.stdout).toContain("fix: pick another devSite.name for web");
  expect(r.status).toBe(1);
});

test("a devSite name that is not one DNS label: red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine(), { cwd: makeRepo("web.test") });
  expect(r.stdout).toContain(
    "✗ every devSite name of this repo is valid and used by one project only",
  );
  expect(r.stdout).toContain("is not one DNS label");
  expect(r.status).toBe(1);
});

test("two projects of this repo declare one name: red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const repo = makeRepo();
  mkdirSync(join(repo, "apps", "api"), { recursive: true });
  writeFileSync(
    join(repo, "apps", "api", "package.json"),
    JSON.stringify({ name: "api", devSite: { name: "Web" } }),
  );
  const r = await doctor(setUpMachine(), { cwd: repo });
  expect(r.stdout).toContain('devSite.name "web" is declared by both');
  expect(r.status).toBe(1);
});

test("outside a repo: the machine checks run and the repo checks are skipped @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const cwd = makeEmptyRepo();
  const r = await doctor(setUpMachine(), { cwd, node: { web: {} } });
  expect(r.stdout).toContain("✓ Caddy's admin API answers");
  expect(r.stdout).toContain(`Skipped the checks of this repo: no package.json#devSite in ${cwd}.`);
  expect(r.status).toBe(0);
});

test("doctor as root refuses, with init's reason", async () => {
  const { runCommand, calls } = runner();
  const io = makeIo({ runCommand });
  io.ctx.env.DEVSITE_UID = "0";
  expect(await runAndRecordScenario(["doctor"], io.ctx)).toBe(1);
  expect(io.stderr.text()).toContain("devsite doctor is running as root.");
  expect(io.stderr.text()).toContain("bunx devsite doctor");
  expect(calls).toEqual([]);
});

// --- review follow-ups: Caddy's own matching rules, guards built another way, storage forms ---

test("a wildcard in the first label matches, as Caddy's host matcher does: red @devsite-node", async () => {
  await mockAdmin([{ match: [{ host: ["*.internal"] }], handle: [], terminal: true }, nodeRoute()]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain("route 0 of server srv0 (*.internal) comes first");
  expect(r.status).toBe(1);
});

// devsite's route with its guard letting in only `ranges`.
function routeAllowing(ranges: string[]) {
  return {
    match: [{ host: ["*.internal", "*.localhost"] }],
    handle: [
      {
        handler: "subroute",
        routes: [
          {
            match: [{ not: [{ remote_ip: { ranges } }] }],
            handle: [{ handler: "static_response", abort: true }],
          },
          { handle: [{ handler: "static_response", status_code: 503 }] },
        ],
      },
    ],
    terminal: true,
  };
}

test("a guard that allows fewer sources still keeps the LAN out: green @devsite-node", async () => {
  await mockAdmin([routeAllowing(["127.0.0.1"])]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain("✓ devsite's route starts with the LAN guard");
});

test("a guard that lets the LAN in: red @devsite-node", async () => {
  await mockAdmin([routeAllowing(["127.0.0.1", "192.168.0.0/16"])]);
  const r = await doctor(setUpMachine());
  expect(r.stdout).toContain(
    "✗ devsite's route starts with the LAN guard — the guard lets 192.168.0.0/16 in, so the LAN reaches the dev servers",
  );
  expect(r.status).toBe(1);
});

test("a one-line `storage file_system <path>`: the CA checks read that storage @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const storage = join(m.dir, "storage");
  writeFileSync(m.caddyfile, `{\n\tstorage file_system ${storage}\n}\n`);
  const r = await doctor(m);
  expect(r.stdout).toContain(`Caddy storage: ${storage} (the Caddyfile's storage line)`);
  expect(r.stdout).toContain("✓ the served certificate chains to the CA in Caddy's storage");
  expect(r.status).toBe(0);
});

test("a storage kind other than file_system: the CA checks read the CA from GET /pki/ca/local @devsite-node", async () => {
  await mockAdmin([nodeRoute()], { caRoot: pki.root });
  const m = setUpMachine();
  writeFileSync(m.caddyfile, "{\n\tstorage redis {\n\t\thost 127.0.0.1\n\t}\n}\n");
  const r = await doctor(m);
  expect(r.stdout).toContain(
    "Caddy storage: not read by devsite (the Caddyfile's storage line, storage redis)",
  );
  expect(r.stdout).toContain("✓ the served certificate chains to the CA in Caddy's storage");
  expect(r.stdout).toContain("✓ that CA is trusted in the keychain");
  expect(r.status).toBe(0);
});

test("a storage devsite cannot read and no CA from the admin API: the CA checks are skipped, not red @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  writeFileSync(m.caddyfile, "{\n\tstorage redis {\n\t\thost 127.0.0.1\n\t}\n}\n");
  const r = await doctor(m);
  expect(r.stdout).toContain(
    "– the served certificate chains to the CA in Caddy's storage — devsite cannot read the Caddyfile's storage line, storage redis, and Caddy's admin API gives no CA",
  );
  expect(r.calls.map((c) => c.cmd)).toEqual(["ps", "brew", "tailscale", TAILSCALE_APP, "security"]);
  expect(r.status).toBe(0);
});

// --- the node ---

test("no node: the node check is red first, with init and the node's log as the fix", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const r = await doctor(m, { node: false });
  const nodeAt = r.stdout.indexOf("✗ the devsite node answers on 127.0.0.1:47380 — no answer");
  expect(nodeAt).toBeGreaterThan(-1);
  expect(nodeAt).toBeLessThan(r.stdout.indexOf("Setup"));
  expect(r.stdout).toContain(
    `fix: run \`bunx devsite init\`; the devsite node's log is ${join(m.home, "Library", "Logs", "devsite", "node.log")}`,
  );
  expect(r.stdout).toContain(
    "– the served certificate chains to the CA in Caddy's storage — the devsite node does not answer",
  );
  expect(r.status).toBe(1);
});

test("a project whose devsite is newer than the node: red, with init in that project's folder @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctor(setUpMachine(), {
    node: { shop: { folder: "/Users/me/Projects/shop", devsiteVersion: "99.0.0" } },
  });
  expect(r.stdout).toContain(
    "✗ no project runs a devsite newer than the devsite node — shop runs 99.0.0",
  );
  expect(r.stdout).toContain("fix: run `bunx devsite init` in /Users/me/Projects/shop");
  expect(r.status).toBe(1);
});

// --- the other machines' nodes ---

// This machine's node on a fake tailnet with one other machine, Mac mini at ::1. On the shared peer port there, a node answers with protocol `theirs`, or `answer` replies for another program.
async function doctorWithOtherMachine(
  m: Machine,
  theirs: number | ((res: import("node:http").ServerResponse) => void),
) {
  const peerPort = await freePort();
  const otherMachine = createServer((_req, res) => {
    if (typeof theirs === "function") return theirs(res);
    res.writeHead(theirs === 1 ? 200 : 400, { "devsite-protocol": String(theirs) });
    res.end("{}");
  });
  await new Promise<void>((r) => otherMachine.listen(peerPort, "::1", r));
  const cwd = makeRepo();
  const node = await startTestNode(undefined, {
    peerPort,
    tailnet: {
      status: {
        BackendState: "Running",
        Self: { HostName: "MacBook Pro", OS: "macOS", UserID: 1, TailscaleIPs: ["127.0.0.1"] },
        Peer: {
          a: { HostName: "Mac mini", OS: "macOS", UserID: 1, TailscaleIPs: ["::1"], Online: true },
        },
      },
    },
  });
  await register(node, "web", { port: 1, folder: join(cwd, "apps", "web") });
  process.env.DEVSITE_NODE = node.url;
  // The node runs in its own process, from the program the app's executable must lead to.
  const systemRoot = makeSystemRoot();
  makeApp(systemRoot, pkg.version, testNodeProgram());
  const r = await doctor(m, { cwd, node: false, env: { DEVSITE_SYSTEM_ROOT: systemRoot } });
  await new Promise((done) => otherMachine.close(done));
  return { ...r, peerPort };
}

test("a machine whose node runs an older protocol is red, with update devsite on that machine @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctorWithOtherMachine(setUpMachine(), 0);
  expect(r.stdout).toContain(
    "✗ the devsite node on Mac mini speaks this node's protocol — it speaks protocol 0, this node 1",
  );
  expect(r.stdout).toContain("fix: update devsite on Mac mini");
  expect(r.status).toBe(1);
});

test("a machine whose node runs a newer protocol is red, with update devsite on this machine @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctorWithOtherMachine(setUpMachine(), 2);
  expect(r.stdout).toContain(
    "✗ the devsite node on Mac mini speaks this node's protocol — it speaks protocol 2, this node 1",
  );
  expect(r.stdout).toContain("fix: update devsite on this machine: run `bunx devsite init`");
});

test("a machine whose node speaks this node's protocol is green @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctorWithOtherMachine(setUpMachine(), 1);
  expect(r.stdout).toContain("Other machines");
  expect(r.stdout).toContain(
    `✓ the devsite node on Mac mini speaks this node's protocol — reached on port ${r.peerPort}`,
  );
  expect(r.status).toBe(0);
});

test("a machine where another program holds the peer port is red, with the doctor run there @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctorWithOtherMachine(setUpMachine(), (res) => res.end("hello"));
  expect(r.stdout).toMatch(
    /✗ the devsite node on Mac mini answers on port \d+ — another program answers there/,
  );
  expect(r.stdout).toContain("fix: run `bunx devsite doctor` on Mac mini: it names the program");
});

// Mac mini's peer ports close every connection, as the macOS firewall does for a runtime it blocks; Tailscale's ping of it gets a pong.
test("a machine that is up while its firewall closes every call to its node is red, as one no call reaches @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const cwd = makeRepo();
  const peerPort = await freePort();
  const unblock = await blockPorts(peerPort, "::1");
  let r: Awaited<ReturnType<typeof doctor>>;
  try {
    const node = await startTestNode(undefined, {
      peerPort,
      tailnet: {
        status: {
          BackendState: "Running",
          Self: { HostName: "MacBook Pro", OS: "macOS", UserID: 1, TailscaleIPs: ["127.0.0.1"] },
          Peer: {
            a: {
              HostName: "Mac mini",
              OS: "macOS",
              UserID: 1,
              TailscaleIPs: ["::1"],
              Online: true,
            },
          },
        },
        pongs: ["::1"],
      },
    });
    process.env.DEVSITE_NODE = node.url;
    r = await doctor(m, { cwd, node: false });
  } finally {
    await unblock();
  }
  expect(r.stdout).toMatch(
    /✗ the devsite node on Mac mini answers on port \d+ — Mac mini is up, but no call reaches its node/,
  );
});

test("a machine no call reaches on the port its node told names that port in the access rules fix", () => {
  const [result] = peerChecks(
    [{ machine: "Mac mini", ip: "100.64.0.2", port: 52011, state: "blocked" }],
    47380,
  );
  expect(result?.state === "red" && result.fix).toContain(
    "allow TCP ports 47380-47384 and 52011 between your machines",
  );
});

// 192.0.2.1 is a documentation address no connection reaches, as a Tailscale access rule drops the port; Tailscale's ping of it gets a pong, as from a machine that is up.
test("a machine that is up while no call reaches its node is red, with the firewall and the access rules as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const cwd = makeRepo();
  const node = await startTestNode(undefined, {
    peerPort: await freePort(),
    tailnet: {
      status: {
        BackendState: "Running",
        Self: { HostName: "MacBook Pro", OS: "macOS", UserID: 1, TailscaleIPs: ["127.0.0.1"] },
        Peer: {
          a: {
            HostName: "Mac mini",
            OS: "macOS",
            UserID: 1,
            TailscaleIPs: ["192.0.2.1"],
            Online: true,
          },
        },
      },
      pongs: ["192.0.2.1"],
    },
  });
  process.env.DEVSITE_NODE = node.url;
  const r = await doctor(m, { cwd, node: false });
  expect(r.stdout).toMatch(
    /✗ the devsite node on Mac mini answers on port \d+ — Mac mini is up, but no call reaches its node/,
  );
  expect(r.stdout).toMatch(
    /fix: a firewall or a Tailscale access rule blocks the port: run `bunx devsite doctor` on Mac mini, which names a macOS firewall block, or allow TCP ports \d+-\d+ between your machines in Tailscale's access rules/,
  );
});

test("a machine whose node refuses this machine's calls is red, with one Tailscale user as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctorWithOtherMachine(setUpMachine(), (res) => {
    res.writeHead(403, { "devsite-protocol": "1" });
    res.end("{}");
  });
  expect(r.stdout).toContain(
    "✗ the devsite node on Mac mini accepts this machine's calls — its Tailscale names another user for this machine",
  );
  expect(r.stdout).toContain("fix: log in both machines to one Tailscale user");
});

test("a peer port another program holds on this machine is red, naming that program @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const holder = createServer();
  const peerPort = await freePort();
  await new Promise<void>((r) => holder.listen(peerPort, "::1", r));
  const cwd = makeRepo();
  const node = await startTestNode(undefined, {
    peerPort,
    tailnet: {
      status: {
        BackendState: "Running",
        Self: { HostName: "MacBook Pro", OS: "macOS", UserID: 1, TailscaleIPs: ["::1"] },
      },
    },
  });
  await register(node, "web", { port: 1, folder: join(cwd, "apps", "web") });
  process.env.DEVSITE_NODE = node.url;
  const r = await doctor(setUpMachine(), {
    cwd,
    node: false,
    answers: { lsof: "p4242\ncsyncthing\n" },
  });
  await new Promise((done) => holder.close(done));
  expect(r.stdout).toContain(
    `✗ the devsite node listens for other machines on [::1]:${peerPort} — syncthing (pid 4242) holds the port; the other machines reach the node on [::1]:${peerPort + 1} meanwhile`,
  );
  expect(r.stdout).toContain("fix: stop syncthing; the devsite node takes the port within 10 s");
  const lsof = r.calls.find((c) => c.cmd === "lsof");
  expect(lsof?.args).toEqual(["-nP", `-iTCP:${peerPort}`, "-sTCP:LISTEN", "-Fpc"]);
  expect(r.status).toBe(1);
});

test("with the peer port and every fallback port taken on this machine, the program on the peer port is named with the port the OS gave the node @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const peerPort = await freePort();
  const release = await holdAllPorts(peerPort, "::1");
  const cwd = makeRepo();
  const node = await startTestNode(undefined, {
    peerPort,
    tailnet: {
      status: {
        BackendState: "Running",
        Self: { HostName: "MacBook Pro", OS: "macOS", UserID: 1, TailscaleIPs: ["::1"] },
      },
    },
  });
  await register(node, "web", { port: 1, folder: join(cwd, "apps", "web") });
  process.env.DEVSITE_NODE = node.url;
  const r = await doctor(setUpMachine(), {
    cwd,
    node: false,
    answers: { lsof: "p4242\ncsyncthing\n" },
  });
  await release();
  const given = savedState(node.home).fallbackPort;
  expect(r.stdout).toContain(
    `✗ the devsite node listens for other machines on [::1]:${peerPort} — syncthing (pid 4242) holds the port; the other machines reach the node on [::1]:${given} meanwhile`,
  );
});

test("a peer port this machine's node holds is green @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const r = await doctorWithOtherMachine(setUpMachine(), 1);
  expect(r.stdout).toMatch(/✓ the devsite node listens for other machines on 127\.0\.0\.1:\d+/);
});

// Both machines have every port of the peer port and its fallback ports taken on their Tailscale IPs, so neither node can tell the other the port the OS gave it (#171).
test("with every port taken on this machine and another program at the other machine's ports, the fix is the init that carries this node's port there @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const peerPort = await freePort();
  const releaseHere = await holdAllPorts(peerPort, THIS_MACHINE.ip);
  const releaseThere = await holdAllPorts(peerPort, OTHER_MACHINE.ip);
  const { here } = await twoMachines({ peerPort, up: true });
  process.env.DEVSITE_NODE = here.url;
  const r = await doctor(setUpMachine(), { cwd: makeRepo(), node: false });
  await Promise.all([releaseHere(), releaseThere()]);
  const given = savedState(here.home).fallbackPort;
  expect(r.stdout).toMatch(
    /✗ the devsite node on Mac mini answers on port \d+ — another program answers there/,
  );
  expect(r.stdout).toContain(
    `fix: another program holds ports ${peerPort}-${peerPort + 4} on this machine too, so the devsite node listens on port ${given}: run \`bunx devsite init --peer-port 'MacBook Pro=${given}'\` on Mac mini`,
  );
});

// Mac mini is up and another program answers at its ports, with no node there to tell this one a port.
test("with a free peer port on this machine, another program at an up machine's ports keeps the doctor run there as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const peerPort = await freePort();
  const releaseThere = await holdAllPorts(peerPort, OTHER_MACHINE.ip);
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: { status: statusJson(THIS_MACHINE, [OTHER_MACHINE]), pongs: [OTHER_MACHINE.ip] },
  });
  process.env.DEVSITE_NODE = here.url;
  const r = await doctor(setUpMachine(), { cwd: makeRepo(), node: false });
  await releaseThere();
  expect(r.stdout).toContain("fix: run `bunx devsite doctor` on Mac mini: it names the program");
  expect(r.stdout).not.toContain("--peer-port");
});

test("with every port taken on this machine, a machine that gives no pong keeps the doctor run there as the fix @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const peerPort = await freePort();
  const releaseHere = await holdAllPorts(peerPort, THIS_MACHINE.ip);
  const releaseThere = await holdAllPorts(peerPort, OTHER_MACHINE.ip);
  const { here } = await twoMachines({ peerPort });
  process.env.DEVSITE_NODE = here.url;
  const r = await doctor(setUpMachine(), { cwd: makeRepo(), node: false });
  await Promise.all([releaseHere(), releaseThere()]);
  expect(r.stdout).toContain("fix: run `bunx devsite doctor` on Mac mini: it names the program");
  expect(r.stdout).not.toContain("--peer-port");
});
