// How init installs the node (ADR 0007): devsite.app, downloaded from the newest GitHub release into /Applications with no sudo, registers the node as its own agent, so macOS starts it at login and names devsite in Login Items.
import {
  cpSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  realpathSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { callNode, NODE_PORT } from "./client.mjs";
import type { CliContext } from "./context";
import { exec } from "./io";
import type { PeerState, Status } from "./node-api";
import { nodeLog, supportDir, systemPath, userHome } from "./paths";
import { isOlder } from "./version";

export const appPath = (ctx: CliContext) => systemPath(ctx.env, "Applications", "devsite.app");
export const appNode = (ctx: CliContext) => join(appPath(ctx), "Contents", "MacOS", "devsite");

// devsite's Team ID; a downloaded app that this team did not sign is never installed.
export const TEAM_ID = "HYZ7NPA77G";
const SIGNED_BY_DEVSITE = `=anchor apple generic and certificate leaf[subject.OU] = "${TEAM_ID}"`;

// The newest release, as GitHub's API names it. DEVSITE_RELEASE_URL points it at a local server in tests.
const RELEASE_URL = "https://api.github.com/repos/dendotai/devsite/releases/latest";
const APP_ASSET = "devsite.app.zip";

// The node as devsite 2.0 installed it: a copy of the CLI in Application Support, started by a LaunchAgent. init moves a machine off it, and uninstall removes what is left.
const LAUNCH_AGENT_LABEL = "ai.den.devsite.node";
export const launchAgentPlist = (ctx: CliContext) =>
  join(userHome(ctx.env), "Library", "LaunchAgents", `${LAUNCH_AGENT_LABEL}.plist`);
export const launchAgentProgramDir = (ctx: CliContext) => join(supportDir(ctx.env), "node");

export type NodeAnswer = { ok: true; status: Status } | { ok: false; why: string };

export async function readNode(): Promise<NodeAnswer> {
  try {
    const res = await callNode("/status", { signal: AbortSignal.timeout(2000) });
    if (!res.ok) return { ok: false, why: `HTTP ${res.status}` };
    return { ok: true, status: (await res.json()) as Status };
  } catch {
    return { ok: false, why: "no answer" };
  }
}

// The node's answer can take 3 s for `tailscale status` plus 1.5 s for a machine that does not reply, so the wait is longer than both.
export async function readPeers(): Promise<PeerState[]> {
  try {
    const res = await callNode("/peers", { signal: AbortSignal.timeout(6000) });
    return res.ok ? ((await res.json()) as PeerState[]) : [];
  } catch {
    return [];
  }
}

// The node reads `tailscale status` for the machine's IP, which can take 3 s. Null once the node saved the port, else why it did not.
// check: the node only answers whether it would save the port.
export async function savePeerPort(
  machine: string,
  port: number,
  check = false,
): Promise<string | null> {
  try {
    const res = await callNode("/peer-ports", {
      method: "POST",
      body: JSON.stringify({ machine, port, check }),
      signal: AbortSignal.timeout(6000),
    });
    if (res.ok) return null;
    const { error } = (await res.json().catch(() => ({}))) as { error?: unknown };
    return typeof error === "string" ? error : `the devsite node answered HTTP ${res.status}`;
  } catch {
    return `the devsite node does not answer on ${nodeAddress()}`;
  }
}

const NODE_WAIT_MS = 5000;

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

// DEVSITE_NODE_WAIT_MS shortens the wait in tests.
function nodeWaitMs(ctx: CliContext): number {
  const set = Number(ctx.env.DEVSITE_NODE_WAIT_MS);
  return ctx.env.DEVSITE_NODE_WAIT_MS && Number.isFinite(set) ? set : NODE_WAIT_MS;
}

// Polls the node until its answer is `wanted` or the wait ends; returns the last answer.
async function waitForAnswer(wanted: boolean, waitMs: number): Promise<NodeAnswer> {
  const deadline = Date.now() + waitMs;
  for (;;) {
    const answer = await readNode();
    if (answer.ok === wanted || Date.now() >= deadline) return answer;
    await sleep(100);
  }
}

export const nodeAddress = () => `127.0.0.1:${NODE_PORT}`;

// An empty DEVSITE_UID must not count: Number("") is 0, which would read as root.
export const userId = (ctx: CliContext) =>
  ctx.env.DEVSITE_UID ? Number(ctx.env.DEVSITE_UID) : (process.getuid?.() ?? -1);

// The version in the app's Info.plist, which build.sh sets to the released version; null with no app.
export function appVersion(ctx: CliContext): string | null {
  try {
    const plist = readFileSync(join(appPath(ctx), "Contents", "Info.plist"), "utf8");
    return (
      plist.match(/<key>CFBundleShortVersionString<\/key>\s*<string>([^<]+)<\/string>/)?.[1] ?? null
    );
  } catch {
    return null;
  }
}

export function signedByDevsite(app: string, ctx: CliContext): boolean {
  return (
    exec("codesign", ["--verify", "--deep", "--strict", `-R${SIGNED_BY_DEVSITE}`, app], ctx, true)
      .status === 0
  );
}

// The node's executable is the app's when both paths lead to one file; a test's app links to the program its node runs from.
export function runsFromApp(runtime: string | undefined, ctx: CliContext): boolean {
  if (runtime === undefined) return false;
  const real = (p: string) => {
    try {
      return realpathSync(p);
    } catch {
      return null;
    }
  };
  const node = real(runtime);
  return node !== null && node === real(appNode(ctx));
}

// The CLI's commands that run in the app (ADR 0007): the app's program shares the terminal and stdin, and its exit code is the CLI's.
export function runAppCommand(args: string[], ctx: CliContext): number {
  if (!existsSync(appNode(ctx))) {
    ctx.stderr.write("devsite.app is not installed. Run `bunx devsite init`.\n");
    return 1;
  }
  const r = ctx.runCommand(appNode(ctx), args, { capture: false });
  return r.error ? 1 : r.status;
}

export function nodeInstalled(ctx: CliContext): boolean {
  return existsSync(appPath(ctx)) || existsSync(launchAgentPlist(ctx));
}

// launchctl and the app's launcher stop a node by SIGTERM, which closes it and tells each follower it is going, so a follower starts a takeover (ADR 0005). A node that still answers after both is no node devsite started.
async function stopNode(command: string, ctx: CliContext) {
  exec("launchctl", ["bootout", `gui/${userId(ctx)}/${LAUNCH_AGENT_LABEL}`], ctx, true);
  if (existsSync(appPath(ctx))) launchApp(["unregister"], ctx);
  const old = await waitForAnswer(false, nodeWaitMs(ctx));
  if (old.ok) {
    throw new Error(
      `process ${old.status.pid} (devsite ${old.status.version}) holds ${nodeAddress()}, and devsite.app did not start it. Stop it, then run ${command} again.`,
    );
  }
}

function removeLaunchAgent(ctx: CliContext) {
  rmSync(launchAgentPlist(ctx), { force: true });
  rmSync(launchAgentProgramDir(ctx), { recursive: true, force: true });
}

// macOS refuses SMAppService's register from a program a shell started, so the launcher runs through `open`; -W waits until it exits.
function launchApp(args: string[], ctx: CliContext) {
  return exec("open", ["-W", "-a", appPath(ctx), "--args", ...args], ctx, true);
}

export async function uninstallNode(ctx: CliContext) {
  await stopNode("uninstall", ctx);
  removeLaunchAgent(ctx);
  rmSync(appPath(ctx), { recursive: true, force: true });
}

type Release = { version: string; zip: string };

type ReleaseAnswer = { ok: true; release: Release } | { ok: false; why: string };

async function newestRelease(ctx: CliContext): Promise<ReleaseAnswer> {
  const url = ctx.env.DEVSITE_RELEASE_URL || RELEASE_URL;
  try {
    const res = await fetch(url, {
      headers: { Accept: "application/vnd.github+json" },
      signal: AbortSignal.timeout(10_000),
    });
    if (!res.ok) return { ok: false, why: `${url} answered HTTP ${res.status}` };
    const body = (await res.json()) as {
      tag_name?: string;
      assets?: { name: string; browser_download_url: string }[];
    };
    const zip = body.assets?.find((a) => a.name === APP_ASSET)?.browser_download_url;
    if (body.tag_name === undefined || zip === undefined) {
      return {
        ok: false,
        why: `the newest release (${body.tag_name ?? "no tag"}) has no ${APP_ASSET}`,
      };
    }
    return { ok: true, release: { version: body.tag_name.replace(/^v/, ""), zip } };
  } catch (e) {
    return { ok: false, why: `${url} did not answer (${(e as Error).message})` };
  }
}

// The app, unzipped and checked in a scratch dir; its path there.
async function downloadApp(release: Release, ctx: CliContext): Promise<string> {
  const dir = mkdtempSync(join(tmpdir(), "devsite-app-"));
  try {
    const zip = join(dir, APP_ASSET);
    const res = await fetch(release.zip, { signal: AbortSignal.timeout(120_000) });
    if (!res.ok) throw new Error(`the download of ${release.zip} answered HTTP ${res.status}`);
    writeFileSync(zip, Buffer.from(await res.arrayBuffer()));
    // ditto is how the release zipped the app, and it keeps the bundle's symlinks and signature whole.
    if (exec("ditto", ["-x", "-k", zip, dir], ctx, true).status !== 0) {
      throw new Error(`\`ditto -x -k ${zip} ${dir}\` could not unzip the app`);
    }
    const app = join(dir, "devsite.app");
    if (!existsSync(app) || !signedByDevsite(app, ctx)) {
      throw new Error(
        `the downloaded devsite.app ${release.version} is not signed by devsite's Team ID (${TEAM_ID}), so init did not install it`,
      );
    }
    return app;
  } catch (e) {
    rmSync(dir, { recursive: true, force: true });
    throw e;
  }
}

// A rename across volumes fails; a copy then moves the app.
function moveInto(from: string, to: string) {
  try {
    renameSync(from, to);
  } catch {
    cpSync(from, to, { recursive: true, verbatimSymlinks: true });
    rmSync(from, { recursive: true, force: true });
  }
}

// The newest release's app, downloaded when it is newer than the signed app installed; null keeps the installed app. Either way, a running node newer than the app that would run stops the install.
async function downloadNewerApp(ctx: CliContext): Promise<string | null> {
  const signed = appVersion(ctx);
  const installed = signed !== null && signedByDevsite(appPath(ctx), ctx) ? signed : null;
  const answer = await newestRelease(ctx);
  if (!answer.ok && installed === null) {
    throw new Error(`init could not download devsite.app: ${answer.why}`);
  }
  const release = answer.ok ? answer.release : null;
  const keep = installed !== null && (release === null || !isOlder(installed, release.version));
  const version = keep ? (installed as string) : (release as Release).version;
  const running = await readNode();
  if (running.ok && isOlder(version, running.status.version)) {
    const app = keep ? `devsite.app ${version} in /Applications` : `the newest release ${version}`;
    throw new Error(
      `the devsite node runs devsite ${running.status.version}, newer than ${app}, and init never installs an older node; stop it, then run init again`,
    );
  }
  return keep ? null : downloadApp(release as Release, ctx);
}

export async function installNode(ctx: CliContext) {
  const downloaded = await downloadNewerApp(ctx);
  // An old node left answering means the new node could not bind its port, and init would read the old one as installed.
  await stopNode("init", ctx);
  removeLaunchAgent(ctx);
  if (downloaded !== null) {
    rmSync(appPath(ctx), { recursive: true, force: true });
    moveInto(downloaded, appPath(ctx));
    rmSync(dirname(downloaded), { recursive: true, force: true });
  }
  launchApp(["register"], ctx);
  const waitMs = nodeWaitMs(ctx);
  if (!(await waitForAnswer(true, waitMs)).ok) {
    throw new Error(
      `the devsite node did not answer within ${waitMs / 1000} s. See its log: ${nodeLog(ctx.env)}`,
    );
  }
}
