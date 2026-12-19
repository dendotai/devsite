// `devsite init` installs devsite.app when it is missing or older than the newest release, then runs the app's `setup` with init's flags (ADR 0007). run(["init"]) in-process over a scratch system root, a local release server, and a scripted runner: tar unpacks a stand-in app, codesign checks it, and the app's program records its call.

import { afterEach, expect, test } from "bun:test";
import { existsSync } from "node:fs";
import { join } from "node:path";
import { appVersion, installApp, TEAM_ID } from "../src/devsite-app";
import { cli, makeApp, makeIo, makeSystemRoot, scriptedRunner, writeApp } from "./helpers";

// The servers a test starts, stopped after it.
const testServers: ReturnType<typeof Bun.serve>[] = [];
afterEach(() => {
  for (const s of testServers.splice(0)) s.stop(true);
  process.env.DEVSITE_NODE = "http://127.0.0.1:9";
});

// A node of another devsite version: only its /status answer matters to the install. The CLI reaches the node through process.env, which the afterEach above points back.
function serveNodeOf(version: string) {
  const node = Bun.serve({
    port: 0,
    fetch: () => Response.json({ version, pid: 1, projects: {} }),
  });
  testServers.push(node);
  process.env.DEVSITE_NODE = `http://127.0.0.1:${node.port}`;
}

// A release server as releases.den.ai gives it: the update feed whose one item is the newest release, as generate_appcast writes it, its enclosure the first of assets.
function serveRelease(tag: string, assets = ["devsite-macos-arm64.tar.gz"]) {
  const downloads: string[] = [];
  const version = tag.replace(/^v/, "");
  const server: ReturnType<typeof Bun.serve> = Bun.serve({
    port: 0,
    fetch(req): Response {
      const path = new URL(req.url).pathname;
      if (path === "/appcast.xml") {
        const enclosure = `http://127.0.0.1:${server.port}/${version}/${assets[0]}`;
        return new Response(
          `<?xml version="1.0" standalone="yes"?>
<rss xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" version="2.0">
    <channel>
        <title>devsite</title>
        <item>
            <title>${version}</title>
            <sparkle:version>${version}</sparkle:version>
            <sparkle:shortVersionString>${version}</sparkle:shortVersionString>
            <enclosure url="${enclosure}" length="13" type="application/octet-stream"/>
        </item>
    </channel>
</rss>
`,
          { headers: { "Content-Type": "application/xml" } },
        );
      }
      downloads.push(path);
      return new Response("archive bytes");
    },
    // Bun answers a thrown handler with a bare 500; the test log then shows why.
    error(e) {
      console.error("release server:", e);
      return new Response(String(e), { status: 500 });
    },
  });
  testServers.push(server);
  return { url: `http://127.0.0.1:${server.port}/appcast.xml`, downloads };
}

type Setup = {
  release?: { url: string };
  // The installed app's version; false: no app.
  app?: string | false;
  // The version of the app tar unpacks.
  unpacked?: string;
  signed?: (app: string) => boolean;
  // What sysctl and sw_vers answer; by default an Apple Silicon machine on macOS 15.
  intel?: boolean;
  macos?: string;
};

// tar unpacks a stand-in devsite.app; the app's program exits 3.
function machine(opts: Setup) {
  const root = makeSystemRoot();
  const program = join(root, "Applications", "devsite.app", "Contents", "MacOS", "devsite");
  const { runCommand, calls } = scriptedRunner((c) => {
    if (c.cmd === "tar")
      writeApp(join(c.args.at(-1) as string, "devsite.app"), opts.unpacked ?? "9.9.9");
    if (c.cmd === "/usr/sbin/sysctl") return opts.intel ? { status: 1 } : { stdout: "1\n" };
    if (c.cmd === "/usr/bin/sw_vers") return { stdout: `${opts.macos ?? "15.5"}\n` };
    return c.cmd === program ? { status: 3 } : {};
  });
  if (opts.app !== false) makeApp(root, opts.app ?? "1.0.0");
  const env = {
    DEVSITE_SYSTEM_ROOT: root,
    DEVSITE_RELEASE_URL: opts.release?.url ?? "http://127.0.0.1:9",
  };
  const ran = () => calls.map((c) => [c.cmd, ...c.args].join(" "));
  return { root, program, runCommand, ran, env, app: join(root, "Applications", "devsite.app") };
}

async function init(argv: string[], opts: Setup = {}) {
  const m = machine(opts);
  const r = await cli(argv, {
    runCommand: m.runCommand,
    env: m.env,
    app: false,
    signed: opts.signed,
  });
  return { ...r, ...m };
}

// The install alone, for the errors it throws.
async function install(opts: Setup) {
  const m = machine(opts);
  const { ctx } = makeIo({ runCommand: m.runCommand, env: m.env, app: false, signed: opts.signed });
  let error: Error | null = null;
  try {
    await installApp(ctx);
  } catch (e) {
    error = e as Error;
  }
  return { error, ctx, ...m };
}

test("init runs devsite.app's setup with its flags, and exits with the setup's code", async () => {
  const r = await init(["init", "--peer-port", "Mac mini=52011", "--ca", "-"]);
  expect(r.ran().filter((c) => c.startsWith(r.program))).toEqual([
    `${r.program} setup --ca - --peer-port Mac mini=52011`,
  ]);
  expect(r.status).toBe(3);
});

test("init installs a missing app from the newest release, then runs its setup", async () => {
  const release = serveRelease("v9.9.9");
  const r = await init(["init"], { release, app: false });
  expect(release.downloads).toEqual(["/9.9.9/devsite-macos-arm64.tar.gz"]);
  expect(r.ran().at(-1)).toBe(`${r.program} setup`);
});

test("init --dry-run installs nothing: it names the newer release, then runs the installed app's setup --dry-run", async () => {
  const release = serveRelease("v9.9.9");
  const r = await init(["init", "--dry-run"], { release });
  expect(r.stdout).toContain("--dry-run: would install devsite.app 9.9.9 in /Applications.");
  expect(release.downloads).toEqual([]);
  expect(r.ran().at(-1)).toBe(`${r.program} setup --dry-run`);
});

test("init --dry-run with no app names the release it would install and runs no setup", async () => {
  const release = serveRelease("v9.9.9");
  const r = await init(["init", "--dry-run"], { release, app: false });
  expect(r.stdout).toContain("--dry-run: would install devsite.app 9.9.9 in /Applications.");
  expect(r.ran().some((c) => c.startsWith(r.program))).toBe(false);
  expect(r.status).toBe(0);
});

test("init downloads the app of the newest release and installs it in /Applications", async () => {
  const release = serveRelease("v9.9.9");
  const checked: string[] = [];
  const r = await install({ release, app: false, signed: (app) => checked.push(app) > 0 });
  expect(r.error).toBeNull();
  expect(release.downloads).toEqual(["/9.9.9/devsite-macos-arm64.tar.gz"]);
  // The unpacked app is checked before it moves into /Applications.
  expect(checked).toHaveLength(1);
  expect(checked[0]).not.toBe(r.app);
  expect(appVersion(r.ctx)).toBe("9.9.9");
});

test("an app that devsite's Team ID did not sign: init refuses it and installs nothing", async () => {
  const release = serveRelease("v9.9.9");
  const r = await install({ release, app: false, signed: () => false });
  expect(r.error?.message).toBe(
    `the downloaded devsite.app 9.9.9 is not signed by devsite's Team ID (${TEAM_ID}), so init did not install it`,
  );
  expect(existsSync(r.app)).toBe(false);
});

test("a release with no devsite-macos-arm64.tar.gz: init names it and installs nothing", async () => {
  const release = serveRelease("v9.9.9", ["devsite-9.9.9.tgz"]);
  const r = await install({ release, app: false });
  expect(r.error?.message).toBe(
    "init could not download devsite.app: the newest release (9.9.9) has no devsite-macos-arm64.tar.gz",
  );
});

test("an installed app as new as the newest release: init downloads nothing", async () => {
  const release = serveRelease("v9.9.9");
  const r = await install({ release, app: "9.9.9" });
  expect(r.error).toBeNull();
  expect(release.downloads).toEqual([]);
});

test("no release server and a signed app installed: init keeps the installed app", async () => {
  const r = await install({ app: "1.0.0" });
  expect(r.error).toBeNull();
  expect(appVersion(r.ctx)).toBe("1.0.0");
});

test("an older installed app: init puts the newest release in its place", async () => {
  const release = serveRelease("v9.9.9");
  const r = await install({ release, app: "1.0.0" });
  expect(r.error).toBeNull();
  expect(appVersion(r.ctx)).toBe("9.9.9");
});

test("a node newer than the newest release and no app: init installs no older node", async () => {
  const release = serveRelease("v9.9.9");
  serveNodeOf("10.0.0");
  const r = await install({ release, app: false });
  expect(r.error?.message).toBe(
    "the devsite node runs devsite 10.0.0, newer than the newest release 9.9.9, and init never installs an older node; stop it, then run init again",
  );
  expect(release.downloads).toEqual([]);
  expect(r.ran()).toEqual([]);
});

test("a node newer than the installed app, which is as new as the newest release: init stops for no older node", async () => {
  const release = serveRelease("v9.9.9");
  serveNodeOf("10.0.0");
  const r = await install({ release, app: "9.9.9" });
  expect(r.error?.message).toBe(
    "the devsite node runs devsite 10.0.0, newer than devsite.app 9.9.9 in /Applications, and init never installs an older node; stop it, then run init again",
  );
});

test("init on an Intel machine stops before the download and installs nothing", async () => {
  const release = serveRelease("v9.9.9");
  const r = await init(["init"], { release, app: false, intel: true });
  expect(r.stderr).toBe(
    "devsite.app needs Apple Silicon and macOS 13 or later; this machine has an Intel chip.\n",
  );
  expect(r.status).toBe(1);
  expect(release.downloads).toEqual([]);
  expect(existsSync(r.app)).toBe(false);
});

test("init on macOS 12 stops before the download, --dry-run too, and installs nothing", async () => {
  for (const argv of [["init"], ["init", "--dry-run"]]) {
    const release = serveRelease("v9.9.9");
    const r = await init(argv, { release, app: false, macos: "12.7.6" });
    expect(r.stderr).toBe(
      "devsite.app needs Apple Silicon and macOS 13 or later; this machine runs macOS 12.7.6.\n",
    );
    expect(r.status).toBe(1);
    expect(release.downloads).toEqual([]);
    expect(existsSync(r.app)).toBe(false);
  }
});
