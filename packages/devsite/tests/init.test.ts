// `devsite init` scenarios: run(["init"]) over a scratch Caddy dir, a scripted runner, a local mock of Caddy's admin API, and a real node. Each test reads what init printed, which commands it ran, and its exit code.

import { afterEach, expect, test } from "bun:test";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { SOCKETFILTERFW } from "../src/checks";
import { type CliContext, processRunner } from "../src/context";
import { appVersion, installNode, TEAM_ID } from "../src/devsite-app";
import { PROTOCOL } from "../src/node-api";
import {
  type CommandCall,
  cli,
  fakeStdin,
  MISSING,
  makeApp,
  makeHome,
  makeIo,
  makeRepo,
  makeSystemRoot,
  scriptedRunner,
  writeApp,
} from "./helpers";
import {
  blockSelfCall,
  HOST,
  installCaddy,
  mockAdmin,
  nodeRoute,
  pki,
  servedWhileUp,
  setUpMachine,
  snapshot,
  staleRoute,
  stopAdmin,
  USER_CADDYFILE,
  useMachine,
  useNodeWith,
} from "./machine";
import { PROTOCOL_HEADER, startTestNode, testNodeProgram, useNodes } from "./node-helpers";
import { freePort, OTHER_MACHINE, savedState, statusJson, THIS_MACHINE } from "./two-machines";

useMachine();
useNodes();

const SET_UP_CADDYFILE = USER_CADDYFILE;

// adapted: what `caddy adapt` prints for the user's Caddyfile (the real `caddy adapt` when left out); null fails the adapt. onBrew: what `brew services start` brings up; onInstall: what `brew install caddy` lays down. onRegister: what the app's register brings up. servedAfterReload: the chain Caddy serves once a `caddy reload` loads the Caddyfile.
type Answers = {
  trusted?: boolean;
  onBrew?: () => void;
  onInstall?: () => void;
  servedAfterReload?: string;
  onRegister?: () => void;
  adapted?: object | null;
  brewFails?: boolean;
  // The macOS firewall is on and blocks the node's runtime, until a sudo call unblocks it.
  firewallBlocks?: boolean;
};

// diff runs for real, so the printed plan carries the real diff; every other command is scripted.
function runner(a: Answers = {}) {
  let unblocked = false;
  let served = pki.served;
  return scriptedRunner((c: CommandCall) => {
    if (c.cmd === "diff") return processRunner(c.cmd, c.args, { capture: c.capture });
    if (c.cmd === "sudo" && c.args.join(" ").includes("--unblockapp")) unblocked = true;
    if (c.cmd === SOCKETFILTERFW && a.firewallBlocks) {
      if (c.args[0] === "--getglobalstate") return { stdout: "Firewall is enabled. (State = 1)" };
      const state = unblocked ? "permitted" : "blocked";
      return { stdout: `Incoming connection to ${c.args[1]} is ${state} ` };
    }
    if (c.cmd === "openssl" && c.args[0] === "s_client") return servedWhileUp(served);
    if (c.cmd === "security") return { status: a.trusted === false ? 1 : 0 };
    if (/(?:^|\/)tailscale$/i.test(c.cmd)) return MISSING;
    if (c.cmd === "brew" && a.brewFails) return { status: 1 };
    if (c.cmd === "brew" && c.args[0] === "services" && c.args[1] !== "info") a.onBrew?.();
    if (c.cmd === "brew" && c.args[0] === "install") a.onInstall?.();
    if (c.cmd === "caddy" && c.args[0] === "reload" && a.servedAfterReload !== undefined) {
      served = a.servedAfterReload;
    }
    if (c.cmd === "open" && c.args.at(-1) === "register") a.onRegister?.();
    if (c.cmd === "caddy" && c.args[0] === "adapt") {
      if (a.adapted === undefined) return processRunner(c.cmd, c.args, { capture: c.capture });
      return a.adapted === null ? { status: 1 } : { stdout: JSON.stringify(a.adapted) };
    }
    return {};
  });
}

// node: false starts no node; by default the node knows the project web.
async function init(
  caddyfile: string,
  opts: {
    argv?: string[];
    answers?: Answers;
    stdin?: CliContext["stdin"];
    node?: false;
    env?: CliContext["env"];
  } = {},
) {
  if (opts.node !== false) await useNodeWith({ web: {} });
  const { runCommand, calls } = runner(opts.answers);
  const env = { DEVSITE_SYSTEM_ROOT: makeSystemRoot(), ...opts.env };
  const r = await cli(opts.argv ?? ["init"], {
    cwd: makeRepo(),
    caddyfile,
    runCommand,
    stdin: opts.stdin ?? fakeStdin("y", true),
    env,
  });
  const ran = calls.filter((c) => c.cmd !== "diff").map((c) => [c.cmd, ...c.args].join(" "));
  // The commands that act on Caddy, the keychain, or the node, in the order they ran; `caddy adapt` and `brew services info` only read.
  const acted = ran.filter(
    (c) =>
      /^(brew|caddy|sudo|launchctl|open )/.test(c) &&
      !c.startsWith("caddy adapt ") &&
      !c.startsWith("brew services info "),
  );
  const app = join(env.DEVSITE_SYSTEM_ROOT as string, "Applications", "devsite.app");
  return { ...r, ran, acted, app };
}

test("a set-up machine: no prompt, no sudo, no reload, nothing written, exit 0 @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const before = snapshot(m.dir);
  // A non-TTY stdin: a prompt would stop the run with exit 1.
  const r = await init(m.caddyfile, { stdin: fakeStdin("", false) });
  expect(r.stdout).toContain("✓ that CA is trusted in the keychain");
  expect(r.stdout).toContain("Nothing to do: init changed nothing.");
  expect(r.stdout).not.toContain("Apply these changes?");
  expect(r.ran).toEqual([
    "ps -axo pid=,ppid=,user=,args=",
    "brew services info caddy --json",
    "tailscale status --json",
    "/Applications/Tailscale.app/Contents/MacOS/Tailscale status --json",
    `openssl s_client -connect 127.0.0.1:443 -servername ${HOST} -showcerts`,
    `security verify-cert -c ${join(m.storage, "pki", "authorities", "local", "root.crt")} -p ssl`,
  ]);
  expect(snapshot(m.dir)).toEqual(before);
  expect(r.status).toBe(0);
});

test("a changed route file with Caddy running: write it and load the config, no sudo, no phone steps, and prints the bun dev line @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await init(m.caddyfile);
  expect(r.stdout).toContain(`Step 1 of 2: write 1 file in ${m.dir}, as the diff below shows`);
  expect(r.stdout).toContain(
    "devsite.d/node.caddy — devsite's route to the devsite node, rewritten",
  );
  expect(r.stdout).toContain("Step 2 of 2: load the Caddy config through Caddy's admin API");
  expect(r.ran).toContain(`caddy reload --config ${m.caddyfile} --adapter caddyfile`);
  expect(r.acted.filter((c) => c.startsWith("sudo") || c.startsWith("brew"))).toEqual([]);
  expect(readFileSync(join(m.dir, "devsite.d", "node.caddy"), "utf8")).toContain(
    "reverse_proxy 127.0.0.1:47380",
  );
  expect(r.stdout).not.toContain("Manual, per-device");
  expect(r.stdout).toContain("From now on, run `bun dev` in any project; it needs no sudo.");
  expect(r.status).toBe(0);
});

test("a macOS firewall that blocks the node's runtime: one step unblocks it in the one sudo call @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const unblock = await blockSelfCall();
  let r: Awaited<ReturnType<typeof init>>;
  try {
    r = await init(m.caddyfile, { answers: { firewallBlocks: true } });
  } finally {
    await unblock();
  }
  expect(r.stdout).toMatch(
    /✗ the macOS firewall lets other machines reach the devsite node — it blocks \//,
  );
  expect(r.stdout).toContain(
    "Step 1 of 1: let other machines reach the devsite node through the macOS firewall  [sudo]",
  );
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toEqual([
    `sudo -p \n  Password for sudo (%u):  sh -c ${SOCKETFILTERFW} --unblockapp ${testNodeProgram()}`,
  ]);
  expect(r.status).toBe(0);
});

test("an untrusted CA: one step, one sudo call, no write and no reload; the check still red after it names that step, and the phone steps show with no bun dev line @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, { answers: { trusted: false } });
  expect(r.stdout).toContain("Step 1 of 1: trust Caddy's local CA  [sudo]");
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toEqual([
    "sudo -p \n  Password for sudo (%u):  sh -c caddy trust",
  ]);
  expect(r.acted.filter((c) => c.startsWith("caddy") || c.startsWith("brew"))).toEqual([]);
  expect(r.status).toBe(0);
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain(
    '      fix: read the output of the step "trust Caddy\'s local CA" above: it ran and this is still red',
  );
  expect(after).not.toContain("fix: run `bunx devsite init`");
  expect(r.stdout).toContain("install and trust the CA root");
  expect(r.stdout).toContain("(iOS: install the profile, then turn it on in Settings");
  expect(r.stdout).not.toContain("bun dev");
});

test("the write step points at the diff in the plan only, not while it runs @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  writeFileSync(m.caddyfile, "import devsite.d/*.caddy # devsite\n");
  const r = await init(m.caddyfile);
  const plan = r.stdout.slice(
    r.stdout.indexOf("\nPlan\n"),
    r.stdout.indexOf("Apply these changes"),
  );
  const run = r.stdout.slice(r.stdout.indexOf("Apply these changes"));
  expect(plan).toContain(", as the diff below shows");
  expect(run).toContain("write 1 file in ");
  expect(run).not.toContain("as the diff below shows");
  expect(run).toContain("✗ the served certificate chains to the CA in Caddy's storage — no CA at ");
  expect(run).toContain("Caddy makes its CA when it first serves a project");
  expect(run).not.toMatch(/^ {6}\S*root\.crt$/m);
});

test("no node: init installs devsite.app as you, before the one sudo call, and the checks after go green @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    node: false,
    answers: { trusted: false, onRegister: () => void useNodeWith() },
  });
  expect(r.stdout).toContain("✗ the devsite node answers on 127.0.0.1:47380 — no answer");
  expect(r.stdout).toContain(
    "Step 1 of 2: install devsite.app in /Applications and start the devsite node at login, as you",
  );
  expect(r.stdout).toContain("Step 2 of 2: trust Caddy's local CA  [sudo]");
  const uid = process.getuid?.();
  expect(r.acted).toEqual([
    `launchctl bootout gui/${uid}/ai.den.devsite.node`,
    `open -W -a ${r.app} --args unregister`,
    `open -W -a ${r.app} --args register`,
    "sudo -p \n  Password for sudo (%u):  sh -c caddy trust",
  ]);
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain("✓ the devsite node answers on 127.0.0.1:47380");
  expect(after).toContain("✓ the devsite node runs from devsite.app, signed by devsite");
});

// The servers a test starts, stopped after it.
const testServers: ReturnType<typeof Bun.serve>[] = [];
afterEach(() => {
  for (const s of testServers.splice(0)) s.stop(true);
});

// A node of another devsite version: only its /status answer matters to the install. useMachine points DEVSITE_NODE back after the test.
function serveNodeOf(version: string) {
  const node = Bun.serve({
    port: 0,
    fetch: () => Response.json({ version, pid: 1, projects: {} }),
  });
  testServers.push(node);
  process.env.DEVSITE_NODE = `http://127.0.0.1:${node.port}`;
}

// A release server as GitHub's API gives it: the newest release's JSON, with devsite.app.zip among its assets.
async function serveRelease(tag: string, assets = ["devsite.app.zip"]) {
  const downloads: string[] = [];
  const server: ReturnType<typeof Bun.serve> = Bun.serve({
    port: 0,
    fetch(req): Response {
      const path = new URL(req.url).pathname;
      if (path === "/latest") {
        return Response.json({
          tag_name: tag,
          assets: assets.map((name) => ({
            name,
            browser_download_url: `http://127.0.0.1:${server.port}/download/${name}`,
          })),
        });
      }
      downloads.push(path);
      return new Response("zip bytes");
    },
  });
  testServers.push(server);
  return { url: `http://127.0.0.1:${server.port}/latest`, downloads };
}

// The install as init's node step runs it, with stand-ins for ditto (it unzips a devsite.app at `unzipped`), open (register starts a node), and codesign (`signed`).
async function installApp(opts: {
  release: { url: string };
  app?: string | false;
  unzipped?: string;
  signed?: (app: string) => boolean;
  legacy?: boolean;
  waitMs?: string;
}) {
  const { runCommand, calls } = scriptedRunner((c) => {
    if (c.cmd === "ditto")
      writeApp(join(c.args.at(-1) as string, "devsite.app"), opts.unzipped ?? "9.9.9");
    if (c.cmd === "open" && c.args.at(-1) === "register") void useNodeWith();
    return {};
  });
  const home = makeHome();
  const { ctx } = makeIo({
    runCommand,
    app: false,
    signed: opts.signed,
    env: {
      DEVSITE_USER_HOME: home,
      DEVSITE_RELEASE_URL: opts.release.url,
      DEVSITE_NODE_WAIT_MS: opts.waitMs ?? "2000",
    },
  });
  const root = ctx.env.DEVSITE_SYSTEM_ROOT as string;
  if (opts.app) makeApp(root, opts.app);
  const plist = join(home, "Library", "LaunchAgents", "ai.den.devsite.node.plist");
  const program = join(home, "Library", "Application Support", "devsite", "node", "cli.js");
  if (opts.legacy) {
    mkdirSync(dirname(plist), { recursive: true });
    mkdirSync(dirname(program), { recursive: true });
    writeFileSync(plist, "");
    writeFileSync(program, "");
  }
  const app = join(root, "Applications", "devsite.app");
  let error: Error | null = null;
  try {
    await installNode(ctx);
  } catch (e) {
    error = e as Error;
  }
  const ran = calls.map((c) => [c.cmd, ...c.args].join(" "));
  return { error, ran, app, ctx, plist, program };
}

test("init downloads the app of the newest release and installs it in /Applications @devsite-node", async () => {
  const release = await serveRelease("v9.9.9");
  const checked: string[] = [];
  const r = await installApp({ release, signed: (app) => checked.push(app) > 0 });
  expect(r.error).toBeNull();
  expect(release.downloads).toEqual(["/download/devsite.app.zip"]);
  // The unzipped app is checked before it moves into /Applications.
  expect(checked).toHaveLength(1);
  expect(checked[0]).not.toBe(r.app);
  expect(appVersion(r.ctx)).toBe("9.9.9");
  expect(r.ran).toContain(`open -W -a ${r.app} --args register`);
});

test("an app that devsite's Team ID did not sign: init refuses it and installs nothing", async () => {
  const release = await serveRelease("v9.9.9");
  const r = await installApp({ release, signed: () => false });
  expect(r.error?.message).toBe(
    `the downloaded devsite.app 9.9.9 is not signed by devsite's Team ID (${TEAM_ID}), so init did not install it`,
  );
  expect(existsSync(r.app)).toBe(false);
  expect(r.ran.some((c) => c.startsWith("open"))).toBe(false);
});

test("a release with no devsite.app.zip: init names it and installs nothing", async () => {
  const release = await serveRelease("v9.9.9", ["devsite-9.9.9.tgz"]);
  const r = await installApp({ release });
  expect(r.error?.message).toBe(
    "init could not download devsite.app: the newest release (v9.9.9) has no devsite.app.zip",
  );
});

test("an installed app as new as the newest release: init registers it with no download @devsite-node", async () => {
  const release = await serveRelease("v9.9.9");
  const r = await installApp({ release, app: "9.9.9" });
  expect(r.error).toBeNull();
  expect(release.downloads).toEqual([]);
  expect(r.ran).toContain(`open -W -a ${r.app} --args register`);
});

test("no release server and a signed app installed: init registers the installed app @devsite-node", async () => {
  const r = await installApp({ release: { url: "http://127.0.0.1:9" }, app: "1.0.0" });
  expect(r.error).toBeNull();
  expect(r.ran).toContain(`open -W -a ${r.app} --args register`);
});

test("an older installed app: init unregisters it, puts the newest release in its place, and registers that @devsite-node", async () => {
  const release = await serveRelease("v9.9.9");
  const r = await installApp({ release, app: "1.0.0" });
  expect(r.error).toBeNull();
  expect(appVersion(r.ctx)).toBe("9.9.9");
  const opens = r.ran.filter((c) => c.startsWith("open"));
  expect(opens).toEqual([
    `open -W -a ${r.app} --args unregister`,
    `open -W -a ${r.app} --args register`,
  ]);
});

test("a node newer than the newest release and no app: init installs no older node", async () => {
  const release = await serveRelease("v9.9.9");
  serveNodeOf("10.0.0");
  const r = await installApp({ release });
  expect(r.error?.message).toBe(
    "the devsite node runs devsite 10.0.0, newer than the newest release 9.9.9, and init never installs an older node; stop it, then run init again",
  );
  expect(release.downloads).toEqual([]);
  expect(r.ran).toEqual([]);
});

test("a node newer than the installed app, which is as new as the newest release: init stops it for no older node", async () => {
  const release = await serveRelease("v9.9.9");
  serveNodeOf("10.0.0");
  const r = await installApp({ release, app: "9.9.9" });
  expect(r.error?.message).toBe(
    "the devsite node runs devsite 10.0.0, newer than devsite.app 9.9.9 in /Applications, and init never installs an older node; stop it, then run init again",
  );
  expect(r.ran).toEqual([]);
});

test("a machine with the old LaunchAgent: init stops that node, removes the LaunchAgent and the copied program, and registers the app @devsite-node", async () => {
  const release = await serveRelease("v9.9.9");
  const r = await installApp({ release, legacy: true });
  expect(r.error).toBeNull();
  expect(r.ran).toContain(`launchctl bootout gui/${process.getuid?.()}/ai.den.devsite.node`);
  expect(existsSync(r.plist)).toBe(false);
  expect(existsSync(dirname(r.program))).toBe(false);
  expect(r.ran.at(-1)).toBe(`open -W -a ${r.app} --args register`);
});

test("a process that still holds the node's port after the stop: the install stops and names it @devsite-node", async () => {
  const release = await serveRelease("v9.9.9");
  const node = await useNodeWith();
  const r = await installApp({ release, app: "9.9.9", waitMs: "300" });
  expect(r.error?.message).toMatch(
    new RegExp(
      `^process ${node.pid} \\(devsite 0\\.0\\.0\\) holds 127\\.0\\.0\\.1:47380, and devsite\\.app did not start it\\. Stop it, then run init again\\.$`,
    ),
  );
  expect(r.ran.some((c) => c.endsWith("--args register"))).toBe(false);
});

test("no node and a CA root the keychain trusts: init plans the node only, with no trust step and no phone steps @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    node: false,
    answers: { onRegister: () => void useNodeWith() },
  });
  expect(r.stdout).toContain("✓ that CA is trusted in the keychain");
  expect(r.stdout).toContain(
    "Step 1 of 1: install devsite.app in /Applications and start the devsite node at login, as you",
  );
  expect(r.ran.some((c) => c.startsWith("sudo"))).toBe(false);
  expect(r.stdout).not.toContain("Manual, per-device");
  expect(r.status).toBe(0);
});

test("a node that does not come up after the install: init stops and names the node's log", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, { node: false, env: { DEVSITE_NODE_WAIT_MS: "300" } });
  expect(r.stderr).toContain(
    `the devsite node did not answer within 0.3 s. See its log: ${join(m.home, "Library", "Logs", "devsite", "node.log")}`,
  );
  expect(r.status).toBe(1);
});

// init runs in the test's process, so its temp files carry the test's pid.
const leftTempFiles = () =>
  readdirSync(tmpdir()).filter((f) => f.startsWith(`devsite.next.${process.pid}.`));

function deadPid(): number {
  const child = Bun.spawnSync(["true"]);
  return child.pid;
}

test("init deletes the temp files a run that no longer runs left, and keeps a running one's @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const dead = join(tmpdir(), `devsite.next.${deadPid()}.0`);
  const live = join(tmpdir(), `devsite.next.${process.pid}.999999`);
  writeFileSync(dead, "");
  writeFileSync(live, "");
  try {
    const r = await init(m.caddyfile, { stdin: fakeStdin("", false) });
    expect(r.status).toBe(0);
    expect(existsSync(dead)).toBe(false);
    expect(existsSync(live)).toBe(true);
  } finally {
    rmSync(live, { force: true });
    rmSync(dead, { force: true });
  }
});

test("init deletes each temp file it writes: after a dry run, a no, a run, and a failed step @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const stale = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const dry = await init(stale.caddyfile, { argv: ["init", "--dry-run"] });
  expect(dry.stdout).toContain("+++ devsite.d/node.caddy");
  expect(leftTempFiles()).toEqual([]);

  const no = await init(stale.caddyfile, { stdin: fakeStdin("n", true) });
  expect(no.stdout).toContain("Apply these changes?");
  expect(leftTempFiles()).toEqual([]);

  const yes = await init(stale.caddyfile);
  expect(yes.status).toBe(0);
  expect(leftTempFiles()).toEqual([]);

  // A machine with no Caddy has no admin API either.
  await stopAdmin();
  const fresh = setUpMachine({ caddyfile: "", root: null, devsiteFiles: false, installed: false });
  const failed = await init(fresh.caddyfile, { answers: { brewFails: true } });
  expect(failed.stderr).toContain("`brew install caddy` failed");
  expect(failed.status).toBe(1);
  expect(leftTempFiles()).toEqual([]);
  // Four init runs: past bun's 5 s default when the whole suite runs at once.
}, 15_000);

test("counts read as plain plurals @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await init(m.caddyfile, { argv: ["init", "--dry-run"] });
  expect(r.stdout).toContain("write 1 file in ");
  expect(r.stdout).toContain("--dry-run: would change 1 file.");
  expect(r.stdout).not.toContain("(s)");
});

test("a file devsite generates whole shows as one line in init, and in full with --dry-run @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE, devsiteFiles: false });
  const r = await init(m.caddyfile, { stdin: fakeStdin("n", true) });
  expect(r.stdout).toContain("devsite.d/node.caddy — devsite's route to the devsite node, new");
  // The load reads node.caddy as the write leaves it, so devsite's route stays.
  expect(r.stdout).not.toContain("drops the route");
  expect(r.stdout).not.toContain("+\thandle_errors 502 503 504 {");
  const dry = await init(m.caddyfile, { argv: ["init", "--dry-run"] });
  expect(dry.stdout).toContain("+\thandle_errors 502 503 504 {");
});

test("a fresh machine with no Caddy and no node: node, install, write, start Caddy, then the one sudo call @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: "", root: null, devsiteFiles: false, installed: false });
  // `brew services start` brings up the admin API, and `launchctl bootstrap` the node, as the real services do.
  const r = await init(m.caddyfile, {
    node: false,
    answers: {
      onInstall: () => installCaddy(m.prefix),
      onBrew: () => void mockAdmin([nodeRoute()]),
      onRegister: () => void useNodeWith(),
    },
  });
  expect(r.stdout).toContain(`✗ Caddy is installed — Homebrew has no caddy formula at ${m.prefix}`);
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain(`✓ Caddy is installed — Homebrew at ${m.prefix}`);
  expect(r.stdout).toContain(
    "Step 1 of 5: install devsite.app in /Applications and start the devsite node at login, as you",
  );
  expect(r.stdout).toContain("Step 2 of 5: install Caddy with Homebrew");
  expect(r.stdout).toContain("Step 3 of 5: write 3 files");
  expect(r.stdout).toContain("Step 4 of 5: start Caddy as you");
  expect(r.stdout).toContain("Step 5 of 5: trust Caddy's local CA  [sudo]");
  expect(r.stdout).toContain(
    "– that CA is trusted in the keychain — no project has run on this machine yet",
  );
  expect(r.acted.filter((c) => !/^(launchctl|open) /.test(c))).toEqual([
    "brew install caddy",
    "brew services start caddy",
    "sudo -p \n  Password for sudo (%u):  sh -c caddy trust",
  ]);
  expect(existsSync(join(m.dir, "devsite.d", "node.caddy"))).toBe(true);
  expect(r.status).toBe(0);
});

test("an installed Caddy that does not run: started with brew services start, not installed @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, { answers: { onBrew: () => void mockAdmin([nodeRoute()]) } });
  expect(r.stdout).toContain("Step 1 of 1: start Caddy as you");
  expect(r.acted).toEqual(["brew services start caddy"]);
  expect(r.status).toBe(0);
});

test("init --dry-run prints the numbered plan and the diff, and changes nothing @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: "", root: null, devsiteFiles: false });
  const before = snapshot(m.dir);
  const r = await init(m.caddyfile, { argv: ["init", "--dry-run"] });
  expect(r.stdout).toContain("\nPlan\n");
  expect(r.stdout).toContain("Step 1 of 3: write 3 files");
  expect(r.stdout).toContain("Step 3 of 3: trust Caddy's local CA  [sudo]");
  expect(r.stdout).toContain("+++ devsite.d/node.caddy");
  expect(r.stdout).toContain("+\t\t\tlifetime 120h");
  expect(r.acted).toEqual([]);
  expect(snapshot(m.dir)).toEqual(before);
  expect(r.status).toBe(0);
});

test("a red check init cannot fix: reported with its fix, no prompt, exit 0 @devsite-node", async () => {
  await mockAdmin([{ handle: [], terminal: true }, nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, { stdin: fakeStdin("", false) });
  expect(r.stdout).toContain("✗ no route before devsite's takes its names");
  expect(r.stdout).toContain("fix: delete that route from Caddy's config");
  expect(r.stdout).toContain("Nothing to do: init changed nothing.");
  expect(r.status).toBe(0);
});

test("Enter answers the prompt with its default, Y: the plan runs @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, { answers: { trusted: false }, stdin: fakeStdin("\r", true) });
  expect(r.stdout).toContain("Apply these changes? [Y/n] y");
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toHaveLength(1);
  expect(r.status).toBe(0);
});

test("on a Russian layout the Y key answers yes: the plan runs @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    answers: { trusted: false },
    stdin: fakeStdin("н", true),
  });
  expect(r.stdout).toContain("Apply these changes? [Y/n] y");
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toHaveLength(1);
  expect(r.status).toBe(0);
});

test("on a Russian layout the N key answers no: nothing runs @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    answers: { trusted: false },
    stdin: fakeStdin("т", true),
  });
  expect(r.stdout).toContain("Apply these changes? [Y/n] n");
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toHaveLength(0);
  expect(r.status).toBe(1);
});

test("a Latin key that is neither y nor n asks again @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    answers: { trusted: false },
    stdin: fakeStdin(["x", "y"], true),
  });
  expect(r.stdout).toContain("\nPress y or n.\n");
  expect(r.stdout).not.toContain("switch to a Latin layout");
  expect(r.stdout).toContain("Apply these changes? [Y/n] y");
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toHaveLength(1);
  expect(r.status).toBe(0);
});

test("a letter of a layout yeah-no does not know asks again, with a hint on the layout @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    answers: { trusted: false },
    stdin: fakeStdin(["ก", "y"], true),
  });
  expect(r.stdout).toContain(
    "Press y or n. A non-Latin layout types another letter, so switch to a Latin layout.",
  );
  expect(r.stdout).toContain("Apply these changes? [Y/n] y");
  expect(r.ran.filter((c) => c.startsWith("sudo"))).toHaveLength(1);
  expect(r.status).toBe(0);
});

test("a certificate from another CA: init loads the Caddyfile, so Caddy uses its storage @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE, root: pki.otherRoot });
  const r = await init(m.caddyfile, { answers: { servedAfterReload: pki.otherServed } });
  expect(r.stdout).toContain(`is served a certificate from another CA`);
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain(`✓ the served certificate chains to the CA in Caddy's storage — ${HOST}`);
  expect(r.stdout).toContain("Step 1 of 1: load the Caddy config through Caddy's admin API");
  expect(r.acted).toEqual([`caddy reload --config ${m.caddyfile} --adapter caddyfile`]);
  expect(r.status).toBe(0);
});

// A route of the user's Caddyfile, as `caddy adapt` and the live config both hold it. The Caddyfile imports devsite.d, so its adapted config holds devsite's route too.
const userSite = { match: [{ host: ["site.example.com"] }], handle: [], terminal: true };
const adaptedWithUserSite = {
  apps: { http: { servers: { srv0: { routes: [nodeRoute(), userSite] } } } },
};
const DROP_LINE = "drops the route for api.example.internal, added at runtime by another tool";

test("a runtime route of another tool: the load step names its hosts, in the plan and in --dry-run @devsite-node", async () => {
  const runtime = { match: [{ host: ["api.example.internal"] }], handle: [], terminal: true };
  await mockAdmin([nodeRoute(), userSite, runtime]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const answers = { adapted: adaptedWithUserSite };
  const dry = await init(m.caddyfile, { argv: ["init", "--dry-run"], answers });
  expect(dry.stdout).toContain("Step 2 of 2: load the Caddy config through Caddy's admin API");
  expect(dry.stdout).toContain(DROP_LINE);
  expect(dry.ran).toContainEqual(
    expect.stringMatching(/^caddy adapt --config \S+\/Caddyfile --adapter caddyfile$/),
  );
  const r = await init(m.caddyfile, { answers });
  expect(r.stdout).toContain(DROP_LINE);
  expect(r.status).toBe(0);
});

test("only devsite's own routes and the Caddyfile's: the load step lists nothing @devsite-node", async () => {
  await mockAdmin([nodeRoute(), userSite]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await init(m.caddyfile, {
    argv: ["init", "--dry-run"],
    answers: { adapted: adaptedWithUserSite },
  });
  expect(r.stdout).toContain("Step 2 of 2: load the Caddy config through Caddy's admin API");
  expect(r.stdout).not.toContain("drops the route");
  expect(r.status).toBe(0);
});

test("a Caddyfile that does not adapt: the load step says it cannot list the dropped routes @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await init(m.caddyfile, { argv: ["init", "--dry-run"], answers: { adapted: null } });
  expect(r.stdout).toContain(
    "cannot list the routes this load drops: `caddy adapt` fails on the Caddyfile as the write leaves it, and the load step shows Caddy's error",
  );
  expect(r.status).toBe(0);
});

test("a runtime route with a match set that has no host matcher: named as a route for every host @devsite-node", async () => {
  const pathOnly = { match: [{ host: ["site.example.com"] }, { path: ["/x"] }], handle: [] };
  await mockAdmin([nodeRoute(), userSite, pathOnly]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await init(m.caddyfile, {
    argv: ["init", "--dry-run"],
    answers: { adapted: adaptedWithUserSite },
  });
  expect(r.stdout).toContain(
    "drops a route that matches every host, added at runtime by another tool",
  );
  expect(r.status).toBe(0);
});

test("a route Caddy loaded from a 1.x site file deleted since: named as a route from a deleted file @devsite-node", async () => {
  // The route `caddy adapt` makes of a 1.x devsite.d/web.internal.caddy site block.
  const fromDeletedFile = {
    match: [{ host: ["web.internal", "web.localhost"] }],
    handle: [{ handler: "subroute", routes: [] }],
    terminal: true,
  };
  await mockAdmin([nodeRoute(), fromDeletedFile]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await init(m.caddyfile, { argv: ["init", "--dry-run"] });
  expect(r.stdout).toContain(
    "drops the route for web.internal, web.localhost, from a Caddyfile site block that no file holds now (a file deleted since Caddy loaded it)",
  );
  expect(r.stdout).not.toContain("added at runtime");
  expect(r.status).toBe(0);
});

test("a Caddyfile that imports a file outside its folder: the load keeps that file's route @devsite-node", async () => {
  const shared = { match: [{ host: ["shared.localhost"] }], handle: [], terminal: true };
  await mockAdmin([nodeRoute(), shared]);
  const m = staleRoute(
    setUpMachine({ caddyfile: `${SET_UP_CADDYFILE}\nimport ../shared/*.caddy\n` }),
  );
  mkdirSync(join(dirname(m.dir), "shared"));
  writeFileSync(
    join(dirname(m.dir), "shared", "site.caddy"),
    'shared.localhost {\n\trespond "x"\n}\n',
  );
  const r = await init(m.caddyfile, { argv: ["init", "--dry-run"] });
  expect(r.stdout).toContain("load the Caddy config through Caddy's admin API");
  expect(r.stdout).not.toContain("drops the route");
  expect(r.stdout).not.toContain("cannot list");
  expect(r.status).toBe(0);
});

// --- a port carried by hand to another machine's node (#171) ---

test("init --peer-port with a value that is not a port stops before any step, naming the value @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, { argv: ["init", "--peer-port", "Mac mini=52o11"] });
  expect(r.stderr).toContain(
    "--peer-port takes <machine>=<port>, as `--peer-port 'Mac mini=52011'`; 52o11 is not a port (1-65535)",
  );
  expect(r.ran).toEqual([]);
  expect(r.status).toBe(1);
});

test("init --peer-port with a machine Tailscale does not list stops before any step, naming the machine @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const before = snapshot(m.dir);
  const r = await init(m.caddyfile, { argv: ["init", "--peer-port", "Mac Studio=52011"] });
  expect(r.stderr).toContain(
    "Tailscale lists no machine of your user named Mac Studio; nothing changed.",
  );
  expect(r.acted).toEqual([]);
  expect(snapshot(m.dir)).toEqual(before);
  expect(r.status).toBe(1);
});

test("init --peer-port saves the port for that machine in the node's state file, as a port that machine's node tells @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  // Mac mini's node on the port it got from the OS, as its other ports are taken.
  const there = createServer((_req, res) => {
    res.writeHead(200, { [PROTOCOL_HEADER]: String(PROTOCOL) });
    res.end("{}");
  });
  const port = await freePort();
  await new Promise<void>((r) => there.listen(port, OTHER_MACHINE.ip, r));
  const node = await startTestNode(undefined, {
    tailnet: { status: statusJson(THIS_MACHINE, [OTHER_MACHINE]) },
  });
  process.env.DEVSITE_NODE = node.url;
  const r = await init(m.caddyfile, {
    argv: ["init", "--peer-port", `Mac mini=${port}`],
    node: false,
    stdin: fakeStdin("", false),
  });
  there.close();
  expect(r.stdout).toContain(
    `Saved port ${port} for Mac mini: this machine's node calls it there.`,
  );
  expect(savedState(node.home).peerPorts).toEqual({ [OTHER_MACHINE.ip]: port });
});

test("init --dry-run --peer-port with a machine Tailscale does not list stops, naming the machine @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const r = await init(m.caddyfile, {
    argv: ["init", "--dry-run", "--peer-port", "Mac Studio=52011"],
  });
  expect(r.stderr).toContain("Tailscale lists no machine of your user named Mac Studio");
  expect(r.status).toBe(1);
});

test("init --dry-run --peer-port with a listed machine saves nothing @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const node = await startTestNode(undefined, {
    tailnet: { status: statusJson(THIS_MACHINE, [OTHER_MACHINE]) },
  });
  process.env.DEVSITE_NODE = node.url;
  const r = await init(m.caddyfile, {
    argv: ["init", "--dry-run", "--peer-port", "Mac mini=52011"],
    node: false,
  });
  expect(r.stdout).toContain("--dry-run: would save port 52011 for Mac mini.");
  expect(savedState(node.home).peerPorts ?? {}).toEqual({});
});
