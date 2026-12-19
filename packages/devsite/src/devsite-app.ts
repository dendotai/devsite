// How init installs devsite.app (ADR 0007): downloaded from the newest release on releases.den.ai into /Applications with no sudo; the app's `setup` then registers the node as the app's own agent, so macOS starts it at login and names devsite in Login Items.
import {
  cpSync,
  existsSync,
  mkdtempSync,
  readFileSync,
  renameSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { callNode } from "./client.mjs";
import type { CliContext } from "./context";
import type { Status } from "./node-api";
import { systemPath } from "./paths";
import { isOlder } from "./version";

export const appPath = (ctx: CliContext) => systemPath(ctx.env, "Applications", "devsite.app");
export const appNode = (ctx: CliContext) => join(appPath(ctx), "Contents", "MacOS", "devsite");

// devsite's Team ID; a downloaded app that this team did not sign is never installed.
export const TEAM_ID = "HYZ7NPA77G";
const SIGNED_BY_DEVSITE = `=anchor apple generic and certificate leaf[subject.OU] = "${TEAM_ID}"`;

// The update feed the node's Sparkle reads, whose item is the newest release. DEVSITE_RELEASE_URL points it at a local server in tests.
const RELEASE_URL = "https://releases.den.ai/devsite/appcast.xml";
const APP_ASSET = "devsite-macos-arm64.tar.gz";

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
    ctx.runCommand("codesign", ["--verify", "--deep", "--strict", `-R${SIGNED_BY_DEVSITE}`, app], {
      capture: true,
    }).status === 0
  );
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

type Release = { version: string; archive: string };

type ReleaseAnswer = { ok: true; release: Release } | { ok: false; why: string };

async function newestRelease(ctx: CliContext): Promise<ReleaseAnswer> {
  const url = ctx.env.DEVSITE_RELEASE_URL || RELEASE_URL;
  try {
    const res = await fetch(url, { signal: AbortSignal.timeout(10_000) });
    if (!res.ok) return { ok: false, why: `${url} answered HTTP ${res.status}` };
    // The feed holds one item, the newest release, as the publish run's generate_appcast writes it.
    const feed = await res.text();
    const version = feed.match(/<sparkle:shortVersionString>([^<]+)<\//)?.[1];
    const archive = feed.match(/<enclosure\s[^>]*url="([^"]+)"/)?.[1]?.replaceAll("&amp;", "&");
    if (version === undefined || !archive?.endsWith(`/${APP_ASSET}`)) {
      return {
        ok: false,
        why: `the newest release (${version ?? "no version"}) has no ${APP_ASSET}`,
      };
    }
    return { ok: true, release: { version, archive } };
  } catch (e) {
    return { ok: false, why: `${url} did not answer (${(e as Error).message})` };
  }
}

// The app, unpacked and checked in a scratch dir; its path there. The release's .tar.gz is the file the updater installs too.
async function downloadApp(release: Release, ctx: CliContext): Promise<string> {
  const dir = mkdtempSync(join(tmpdir(), "devsite-app-"));
  try {
    const archive = join(dir, APP_ASSET);
    const res = await fetch(release.archive, { signal: AbortSignal.timeout(120_000) });
    if (!res.ok) throw new Error(`the download of ${release.archive} answered HTTP ${res.status}`);
    writeFileSync(archive, Buffer.from(await res.arrayBuffer()));
    if (
      ctx.runCommand("tar", ["-x", "-z", "-f", archive, "-C", dir], { capture: true }).status !== 0
    ) {
      throw new Error(`\`tar -x -z -f ${archive} -C ${dir}\` could not unpack the app`);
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

// The newest release, when it is newer than the signed app installed; null keeps the installed app. Either way, a running node newer than the app that would run stops the install.
export async function releaseToInstall(ctx: CliContext): Promise<Release | null> {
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
  return keep ? null : release;
}

// The app keeps running its node while init replaces it, and the app's `setup` then restarts the node from the new app.
export async function installApp(ctx: CliContext) {
  const release = await releaseToInstall(ctx);
  if (release === null) return;
  const downloaded = await downloadApp(release, ctx);
  rmSync(appPath(ctx), { recursive: true, force: true });
  moveInto(downloaded, appPath(ctx));
  rmSync(dirname(downloaded), { recursive: true, force: true });
}
