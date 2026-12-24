// The Vite plugin, a client of the node, through its Vite hooks: its requests go to a real test node, and a local HTTP server stands in for Vite's dev server.

import { cpSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { json } from "node:stream/consumers";
import { setTimeout as sleep } from "node:timers/promises";
import { afterEach, expect, test, vi } from "vitest";
import pkg from "../package.json";
import { devsite } from "../src/vite.mjs";
import { fakeViteServer, makeViteRoot, viteConfigHook, viteConfigureServerHook } from "./helpers";
import {
  listen,
  register,
  startDevServer,
  startTestNode,
  status,
  until,
  useNodes,
  viaNode,
} from "./node-helpers";

useNodes();

const ENV = { command: "serve", mode: "development" } as const;

const savedNode = process.env.DEVSITE_NODE;
afterEach(() => {
  vi.restoreAllMocks();
  vi.unstubAllGlobals();
  process.env.DEVSITE_NODE = savedNode;
});

test("no package.json at the Vite root: no-op instead of an ENOENT crash", () => {
  const plugin = devsite();
  expect(viteConfigHook(plugin)({ root: makeViteRoot() }, ENV)).toBeUndefined();
});

test("unparseable package.json: no-op", () => {
  const root = makeViteRoot();
  writeFileSync(join(root, "package.json"), "not json {");
  const plugin = devsite();
  expect(viteConfigHook(plugin)({ root }, ENV)).toBeUndefined();
});

test("package.json without a devSite name: no-op", () => {
  const plugin = devsite();
  const result = viteConfigHook(plugin)({ root: makeViteRoot({ name: "x" }) }, ENV);
  expect(result).toBeUndefined();
});

test("devSite.name present: Vite binds an OS-assigned port on loopback, and the HMR client uses the page's own protocol and port", async () => {
  const plugin = devsite();
  const result = await viteConfigHook(plugin)(
    { root: makeViteRoot({ name: "web", devSite: { name: "web" } }) },
    ENV,
  );
  expect(result?.server?.allowedHosts).toEqual(["web.internal"]);
  expect(result?.server?.port).toBe(0);
  expect(result?.server?.strictPort).toBeUndefined();
  // Only the node, on this machine, connects to Vite; any other address puts the dev server on the local network.
  expect(result?.server?.host).toBe("127.0.0.1");
  expect(result?.server?.ws).toBeUndefined();
});

// Runs the plugin's hooks for a Vite root as `bun dev` does, with the fake server bound to `port`.
async function start(packageJson: object, port: number, makePlugin = devsite) {
  const root = makeViteRoot(packageJson);
  const plugin = makePlugin();
  await viteConfigHook(plugin)({ root }, ENV);
  const fake = fakeViteServer(port);
  viteConfigureServerHook(plugin)(fake.server as never);
  fake.httpServer.emit("listening");
  await plugin.api.settled;
  return { root, fake };
}

test("on listening, the node gets the name, the bound port and the folder, and the project opens at both names @devsite-node", async () => {
  const node = await startTestNode();
  process.env.DEVSITE_NODE = node.url;
  const dev = await startDevServer();
  const { root, fake } = await start({ name: "@acme/web", devSite: { name: "web" } }, dev.port);
  expect((await status(node)).projects.web).toMatchObject({
    port: dev.port,
    folder: root,
    project: "@acme/web",
    live: true,
  });
  expect((await viaNode(node, "web.internal")).body).toMatch(/^web \//);
  expect((await viaNode(node, "web.localhost")).body).toMatch(/^web \//);
  expect(fake.infos).toEqual([
    `devsite: https://web.internal and https://web.localhost → 127.0.0.1:${dev.port}`,
  ]);
  expect(fake.warns).toEqual([]);
});

// A start the node refuses, and the exit code the plugin set for this process, which the test run must not keep.
async function startRefused() {
  const before = process.exitCode;
  const { fake } = await start({ name: "web", devSite: { name: "web" } }, 54321);
  const exitCode = process.exitCode;
  process.exitCode = before;
  return { fake, exitCode };
}

// The plugin as a project's node_modules holds it, at that devsite version.
async function pluginAt(version: string): Promise<typeof devsite> {
  const pkgDir = mkdtempSync(join(tmpdir(), "devsite-pkg-"));
  cpSync(join(import.meta.dirname, "../src"), join(pkgDir, "src"), {
    recursive: true,
    filter: (path) => !path.endsWith(".ts"),
  });
  writeFileSync(join(pkgDir, "package.json"), JSON.stringify({ version }));
  return (await import(join(pkgDir, "src/vite.mjs"))).devsite;
}

test("a node older than the project's devsite: bun dev says the node updates now @devsite-node", async () => {
  const log = join(mkdtempSync(join(tmpdir(), "devsite-updater-")), "updater.log");
  const node = await startTestNode({ DEVSITE_UPDATER_LOG: log });
  process.env.DEVSITE_NODE = node.url;
  const dev = await startDevServer();
  const { fake } = await start(
    { name: "web", devSite: { name: "web" } },
    dev.port,
    await pluginAt("2.4.0"),
  );
  expect(fake.infos).toEqual([
    `devsite: the devsite node ${pkg.version} is older than this project's devsite 2.4.0; it updates now`,
    `devsite: https://web.internal and https://web.localhost → 127.0.0.1:${dev.port}`,
  ]);
  expect(fake.warns).toEqual([]);
});

test("a second dev server of one name: bun dev names the directory of the first, which gets the name back @devsite-node", async () => {
  const node = await startTestNode();
  process.env.DEVSITE_NODE = node.url;
  const first = await startDevServer("first");
  await register(node, "web", { port: first.port, folder: join(node.home, "Projects/wéb") });
  const second = await startDevServer("second");
  const { fake } = await start({ name: "web", devSite: { name: "web" } }, second.port);
  expect(fake.infos).toEqual([
    "devsite: web also runs from ~/Projects/wéb; its names open this dev server until it stops",
    `devsite: https://web.internal and https://web.localhost → 127.0.0.1:${second.port}`,
  ]);
});

test("a mixed-case devSite.name registers the lowercase name @devsite-node", async () => {
  const node = await startTestNode();
  process.env.DEVSITE_NODE = node.url;
  const dev = await startDevServer();
  await start({ name: "web", devSite: { name: "Web" } }, dev.port);
  expect(Object.keys((await status(node)).projects)).toEqual(["web"]);
});

test("a stop of the dev server tells the node, so the project is no longer live @devsite-node", async () => {
  const node = await startTestNode();
  process.env.DEVSITE_NODE = node.url;
  const dev = await startDevServer();
  const { fake } = await start({ name: "web", devSite: { name: "web" } }, dev.port);
  fake.httpServer.emit("close");
  await until(async () => (await viaNode(node, "web.internal")).status === 503, 5000);
  expect((await status(node)).projects.web?.live).toBe(false);
});

// The other machine's node is a server on 127.0.0.1 that says `web` is live there, and `tailscale status` lists that machine alone.
test("a name live on another machine stops the dev server with the node's words, and exits 1 @devsite-node", async () => {
  const project = { folder: "~/Projects/acme-web", live: true, project: "@acme/web" };
  const peerPort = await listen(
    createServer((_req, res) => {
      res.setHeader("devsite-protocol", "1");
      res.end(JSON.stringify({ project }));
    }),
  );
  const device = { OS: "macOS", UserID: 1 };
  const tailnet = {
    BackendState: "Running",
    Self: { ...device, HostName: "MacBook Pro", TailscaleIPs: [] },
    Peer: { a: { ...device, HostName: "Mac mini", TailscaleIPs: ["127.0.0.1"], Online: true } },
  };
  const tailscale = join(mkdtempSync(join(tmpdir(), "devsite-tailscale-")), "tailscale");
  writeFileSync(tailscale, `#!/bin/sh\necho '${JSON.stringify(tailnet)}'\n`, { mode: 0o755 });
  const node = await startTestNode({
    DEVSITE_TAILSCALE: tailscale,
    DEVSITE_PEER_PORT: String(peerPort),
  });
  process.env.DEVSITE_NODE = node.url;
  const { fake, exitCode } = await startRefused();
  expect(fake.errors).toEqual(["devsite: web.internal runs on Mac mini from ~/Projects/acme-web"]);
  expect(fake.state.closed).toBe(true);
  expect(exitCode).toBe(1);
  expect((await status(node)).projects).toEqual({});
});

test("no node: one warning with the fix and the raw local URL, and the dev server keeps running", async () => {
  // tests/setup.ts points the clients at a port with no listener.
  const { fake } = await start({ name: "web", devSite: { name: "web" } }, 54321);
  expect(fake.warns).toEqual([
    "devsite: the devsite node does not answer — run bunx devsite doctor\n" +
      "devsite: the dev server runs at http://127.0.0.1:54321/ only; HMR works only through the https names.",
  ]);
  expect(fake.infos).toEqual([]);
});

test("a node that answers an error: the warning names the status", async () => {
  const server = createServer((_req, res) => {
    res.statusCode = 500;
    res.end();
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  process.env.DEVSITE_NODE = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const { fake } = await start({ name: "web", devSite: { name: "web" } }, 54321);
  server.close();
  expect(fake.warns[0]).toMatch(
    /^devsite: the devsite node answered HTTP 500 — run bunx devsite doctor/,
  );
});

test("the registration carries the dev server's pid and the npm values only its process can read", async () => {
  let sent: unknown;
  const server = createServer((req, res) => {
    let text = "";
    req.on("data", (c) => {
      text += c;
    });
    req.on("end", () => {
      sent = JSON.parse(text);
      res.end("{}");
    });
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  process.env.DEVSITE_NODE = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const npm = {
    INIT_CWD: "/Users/me/Projects/shop",
    npm_package_json: "/Users/me/Projects/shop/apps/web/package.json",
    npm_package_name: "web",
    npm_lifecycle_event: "dev",
  };
  const saved = { ...process.env };
  Object.assign(process.env, npm);
  try {
    await start({ name: "web", devSite: { name: "web" } }, 54321);
  } finally {
    for (const key of Object.keys(npm)) {
      if (saved[key] === undefined) delete process.env[key];
      else process.env[key] = saved[key];
    }
    server.close();
  }
  expect(sent).toMatchObject({ pid: process.pid, env: npm });
});

test("a name live on another machine stops the dev server with the node's error, and exits 1", async () => {
  const server = createServer((_req, res) => {
    res.writeHead(409, { "content-type": "application/json" });
    res.end(JSON.stringify({ error: "web.internal runs on Mac mini from ~/Projects/acme-web" }));
  });
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  process.env.DEVSITE_NODE = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
  const { fake, exitCode } = await startRefused();
  server.close();
  expect(fake.errors).toEqual(["devsite: web.internal runs on Mac mini from ~/Projects/acme-web"]);
  expect(fake.state.closed).toBe(true);
  expect(exitCode).toBe(1);
  expect(fake.warns).toEqual([]);
  expect(fake.infos).toEqual([]);
});

test("a devSite.name that keeps the old .internal suffix is refused with the bare name", () => {
  const plugin = devsite();
  expect(() =>
    viteConfigHook(plugin)(
      { root: makeViteRoot({ name: "web", devSite: { name: "web.internal" } }) },
      ENV,
    ),
  ).toThrow('write "web"');
});

test("a devSite.name that is not a string is refused", () => {
  const plugin = devsite();
  expect(() =>
    viteConfigHook(plugin)({ root: makeViteRoot({ name: "web", devSite: { name: 42 } }) }, ENV),
  ).toThrow("not one DNS label");
});

test("a devSite.name with a dot or a space stops the dev server", () => {
  for (const name of ["web.test", "my app"]) {
    const plugin = devsite();
    expect(() =>
      viteConfigHook(plugin)({ root: makeViteRoot({ name: "web", devSite: { name } }) }, ENV),
    ).toThrow("not one DNS label");
  }
});

// A server that stands in for the node: it keeps each request and answers with `answer`.
async function standInNode(
  answer: { status?: number; headers?: Record<string, string>; body?: string } = {},
) {
  const requests: { method?: string; path?: string; body: unknown }[] = [];
  const port = await listen(
    createServer(async (req, res) => {
      requests.push({ method: req.method, path: req.url, body: await json(req) });
      res.writeHead(answer.status ?? 200, answer.headers);
      res.end(answer.body);
    }),
  );
  process.env.DEVSITE_NODE = `http://127.0.0.1:${port}`;
  return requests;
}

const WEB = { name: "web", devSite: { name: "web" } };

test("a node that updates now, and a second dev server of the name: bun dev says both before the URLs", async () => {
  await standInNode({
    headers: { "devsite-update": "2.3.0", "devsite-also-in": encodeURIComponent("~/Projects/wéb") },
  });
  const { fake } = await start(WEB, 54321);
  expect(fake.infos).toEqual([
    `devsite: the devsite node 2.3.0 is older than this project's devsite ${pkg.version}; it updates now`,
    "devsite: web also runs from ~/Projects/wéb; its names open this dev server until it stops",
    "devsite: https://web.internal and https://web.localhost → 127.0.0.1:54321",
  ]);
});

test("a refusal with no words of its own: the error still says why the dev server stops", async () => {
  for (const body of ["", "{}"]) {
    await standInNode({ status: 409, body });
    const { fake, exitCode } = await startRefused();
    expect(fake.errors).toEqual(["devsite: web.internal runs on another machine"]);
    expect(exitCode).toBe(1);
  }
});

test("a dev server that closes tells the node its port", async () => {
  const requests = await standInNode();
  const { fake } = await start(WEB, 54321);
  fake.httpServer.emit("close");
  await vi.waitFor(
    () =>
      expect(requests.at(-1)).toEqual({
        method: "POST",
        path: "/projects/web/stop",
        body: { port: 54321 },
      }),
    // Vitest's default of 1 second is too short on a busy machine.
    { timeout: 20_000 },
  );
});

test("a node that is gone when the dev server closes does not crash Vite", async () => {
  await standInNode();
  const { fake } = await start(WEB, 54321);
  const crash = vi.fn();
  process.on("unhandledRejection", crash);
  // A plain function, because a Vitest mock handles the rejection of the promise it returns.
  let requests = 0;
  vi.stubGlobal("fetch", async () => {
    requests++;
    throw new TypeError("fetch failed");
  });
  fake.httpServer.emit("close");
  // Node reports an unhandled rejection before the next timer.
  await sleep(0);
  process.off("unhandledRejection", crash);
  expect(requests).toBe(1);
  expect(crash).not.toHaveBeenCalled();
});

test("a package with no name registers under its devSite name", async () => {
  const requests = await standInNode();
  await start({ devSite: { name: "web" } }, 54321);
  expect(requests[0]?.body).toMatchObject({ project: "web" });
});

test("a Vite config with no root reads the package.json of the directory Vite starts in", async () => {
  vi.spyOn(process, "cwd").mockReturnValue(makeViteRoot(WEB));
  const result = await viteConfigHook(devsite())({}, ENV);
  expect(result?.server?.allowedHosts).toEqual(["web.internal"]);
});

test("a project with no devSite name, and a server with no TCP port, register nothing and log nothing", async () => {
  const requests = await standInNode();
  const unnamed = await start({ name: "web" }, 54321);
  const plugin = devsite();
  await viteConfigHook(plugin)({ root: makeViteRoot(WEB) }, ENV);
  for (const address of [null, "/tmp/vite.sock"]) {
    const fake = fakeViteServer(0);
    Object.assign(fake.httpServer, { address: () => address });
    viteConfigureServerHook(plugin)(fake.server as never);
    fake.httpServer.emit("listening");
    await plugin.api.settled;
    expect([...fake.infos, ...fake.warns, ...fake.errors]).toEqual([]);
  }
  expect([...unnamed.fake.infos, ...unnamed.fake.warns]).toEqual([]);
  expect(requests).toEqual([]);
});

test("Vite in middleware mode, which has no server of its own, starts with the plugin", async () => {
  const plugin = devsite();
  await viteConfigHook(plugin)({ root: makeViteRoot(WEB) }, ENV);
  const { server } = fakeViteServer(0);
  expect(() =>
    viteConfigureServerHook(plugin)({ ...server, httpServer: null } as never),
  ).not.toThrow();
});
