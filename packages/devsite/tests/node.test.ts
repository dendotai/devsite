// The node (ADR 0005), driven over HTTP as Caddy and the clients drive it: each test starts a real node in its own process.
import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import {
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer, request } from "node:http";
import { type AddressInfo, connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import pkg from "../package.json";
import {
  CLOSE_AFTER_ANSWER,
  expectNoRequestInMemory,
  expectOneRequestInMemory,
  nodeCommand,
  openRequest,
  register,
  startDevServer,
  startedByAgent,
  startFailingDevServer,
  startTestNode,
  status,
  upgrade,
  useNodes,
  viaNode,
} from "./node-helpers";
import { until } from "./takeover-helpers";

useNodes();

test("a registered project answers at both names through the node @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  expect((await register(node, "web", { port: dev.port })).status).toBe(200);
  const internal = await viaNode(node, "web.internal", "/src/main.ts");
  expect(internal).toMatchObject({ status: 200, body: "web /src/main.ts host=web.internal" });
  const localhost = await viaNode(node, "web.localhost:443");
  expect(localhost.body).toBe("web / host=web.localhost:443");
});

test("several projects run at once, each on its own port @devsite-node", async () => {
  const node = await startTestNode();
  const web = await startDevServer("web");
  const api = await startDevServer("api");
  await register(node, "web", { port: web.port });
  await register(node, "api", { port: api.port });
  expect((await viaNode(node, "web.internal")).body).toStartWith("web ");
  expect((await viaNode(node, "api.internal")).body).toStartWith("api ");
});

test("HMR: a WebSocket upgrade reaches the dev server and its bytes flow both ways @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port });
  const got = await upgrade(node, "web.internal", "ping");
  expect(got).toStartWith("HTTP/1.1 101 Switching Protocols");
  expect(got).toEndWith("ping");
});

test("a stopped project shows the offline page with where it last ran, and not live @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", {
    port: dev.port,
    folder: "/Users/me/Projects/web",
    project: "@acme/web",
  });
  await fetch(`${node.url}/projects/web/stop`, {
    method: "POST",
    body: JSON.stringify({ port: dev.port }),
  });
  const page = await viaNode(node, "web.localhost");
  expect(page.status).toBe(503);
  expect(page.headers["content-type"]).toBe("text/html; charset=utf-8");
  expect(page.headers["cache-control"]).toBe("no-store");
  expect(page.body).toContain('dev server for <em class="host">web.localhost</em> is not running');
  expect(page.body).toContain("<dt>last ran in</dt><dd>/Users/me/Projects/web</dd>");
  expect(page.body).toContain("<dt>live</dt><dd>no</dd>");
  // The page's script writes it in the viewer's local time.
  expect(page.body).toMatch(/<dt>last used<\/dt><dd><time datetime="[\d-]+T[\d:]+Z">/);
  expect(page.body).toContain("<span>@acme/web</span>");
  expect(page.body).not.toContain("started with");
  expect(page.body).not.toContain("__");
});

test("the offline page shows the command that last started the dev server, in its folder @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  const { pid, folder } = await startedByAgent();
  await register(node, "web", { port: dev.port, pid });
  await dev.close();
  const page = await viaNode(node, "web.localhost");
  expect(page.body).toContain(`<dt>started with</dt><dd>cd ${folder} &#38;&#38; bun run dev</dd>`);
  const file = join(node.home, "Library", "Application Support", "devsite", "state.json");
  expect(JSON.parse(readFileSync(file, "utf8")).projects.web.startCommand).toEqual({
    cwd: folder,
    command: "bun run dev",
  });
});

test("a dev server that died with no stop: the next request shows the offline page, and the project is no longer live @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port });
  await dev.close();
  const page = await viaNode(node, "web.internal");
  expect(page.status).toBe(503);
  expect(page.body).toContain("<dt>live</dt><dd>no</dd>");
  expect((await status(node)).projects.web?.live).toBe(false);
});

test("a browser that drops a request before the dev server answers leaves the project live @devsite-node", async () => {
  const node = await startTestNode();
  // A dev server still busy with the request, as Vite is while it transforms a module.
  const reached = Promise.withResolvers<void>();
  const dropped = Promise.withResolvers<void>();
  const dev = createServer((req) => {
    req.socket.once("close", () => dropped.resolve());
    reached.resolve();
  });
  await new Promise<void>((r) => dev.listen(0, "127.0.0.1", r));
  try {
    await register(node, "web", { port: (dev.address() as AddressInfo).port });
    const req = request({ host: "127.0.0.1", port: node.port, headers: { host: "web.internal" } });
    req.on("error", () => undefined);
    req.end();
    await reached.promise;
    req.destroy();
    await dropped.promise;
    expect((await status(node)).projects.web?.live).toBe(true);
  } finally {
    dev.closeAllConnections();
    await new Promise((r) => dev.close(r));
  }
});

test("status asks each live project's dev server, so a dead one reads as not live @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port });
  expect((await status(node)).projects.web?.live).toBe(true);
  await dev.close();
  expect((await status(node)).projects.web?.live).toBe(false);
});

const stop = (node: { url: string }, name: string, port: number) =>
  fetch(`${node.url}/projects/${name}/stop`, { method: "POST", body: JSON.stringify({ port }) });

test("a name no project used on this machine: the offline page says so, with 404 @devsite-node", async () => {
  const node = await startTestNode();
  const page = await viaNode(node, "nope.localhost");
  expect(page.status).toBe(404);
  expect(page.body).toContain(
    'No project named <em class="host">nope</em> has run on this machine.',
  );
});

// The default test setup gives the node no list of the other machines, as before Tailscale connects.
test("with no list of the other machines, a .internal name not live here: the page says devsite cannot look for it yet, with 503 @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port, folder: "/Users/me/Projects/web" });
  await dev.close();
  const heading = (host: string) =>
    `devsite cannot look for <em class="host">${host}</em> on your other machines yet`;
  const never = await viaNode(node, "nope.internal");
  expect(never.status).toBe(503);
  expect(never.body).toContain(heading("nope.internal"));
  expect(never.body).toContain("<p>Tailscale is not connected.</p>");
  expect(never.body).not.toContain("No project named");
  const ran = await viaNode(node, "web.internal");
  expect(ran.status).toBe(503);
  expect(ran.body).toContain(heading("web.internal"));
  expect(ran.body).toContain("<p>Tailscale is not connected.</p>");
  expect(ran.body).toContain("<dt>last ran in</dt><dd>/Users/me/Projects/web</dd>");
  expect(ran.body).not.toContain("__");
});

test("the state lives in Application Support and outlives the node @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port, devsiteVersion: "1.2.3" });
  const file = join(node.home, "Library", "Application Support", "devsite", "state.json");
  const saved = JSON.parse(readFileSync(file, "utf8"));
  expect(saved.projects.web).toMatchObject({
    port: dev.port,
    folder: "/Users/me/Projects/web",
    live: true,
    devsiteVersion: "1.2.3",
  });
  // The moment of the start, so two machines' runs on one day have an order.
  expect(saved.projects.web.lastUsed).toMatch(/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/);
  expect(Math.abs(Date.now() - Date.parse(saved.projects.web.lastUsed))).toBeLessThan(60_000);
  await node.stop();
  const again = await startTestNode(node.home);
  expect((await viaNode(again, "web.internal")).body).toStartWith("web ");
});

test("a node that stops right after many changes leaves the last of each in its state file @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  const names = Array.from({ length: 40 }, (_, i) => `web-${i}`);
  await Promise.all(names.map((name, i) => register(node, name, { port: 1000 + i })));
  await register(node, "last", { port: dev.port });
  // The stops answer before they are on disk.
  await Promise.all(names.map((name, i) => stop(node, name, 1000 + i)));
  await node.stop();
  const file = join(node.home, "Library", "Application Support", "devsite", "state.json");
  const { projects } = JSON.parse(readFileSync(file, "utf8"));
  const live = Object.keys(projects).filter((name) => projects[name].live);
  expect(live).toEqual(["last"]);
  expect(Object.keys(projects)).toHaveLength(41);
});

test("status names the node's devsite version @devsite-node", async () => {
  const node = await startTestNode();
  expect((await status(node)).version).toBe(pkg.version);
});

test("a test build's node starts its updater stand-in once, which records the start @devsite-node", async () => {
  const log = join(mkdtempSync(join(tmpdir(), "devsite-updater-")), "updater.log");
  await startTestNode(undefined, { env: { DEVSITE_UPDATER_LOG: log } });
  expect(readFileSync(log, "utf8")).toBe("start\n");
});

// The updater runs its checks in order, so the newer project's check, recorded last, shows that the earlier ones recorded none.
test("only a project with a newer devsite starts an update check, at once, and its answer names the node's version @devsite-node", async () => {
  const log = join(mkdtempSync(join(tmpdir(), "devsite-updater-")), "updater.log");
  const node = await startTestNode(undefined, { env: { DEVSITE_UPDATER_LOG: log } });
  const dev = await startDevServer();
  for (const devsiteVersion of [pkg.version, "", "0.0.0-beta"]) {
    const res = await register(node, "web", { port: dev.port, devsiteVersion });
    expect(res.headers.get("devsite-update")).toBeNull();
  }
  const res = await register(node, "web", { port: dev.port, devsiteVersion: "99.0.0" });
  expect(res.headers.get("devsite-update")).toBe(pkg.version);
  await until(() => readFileSync(log, "utf8") !== "start\n", 2000);
  expect(readFileSync(log, "utf8")).toBe("start\ncheck\n");
});

test("a node with no updater starts no check for a newer project, and its answer says no update @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  const res = await register(node, "web", { port: dev.port, devsiteVersion: "99.0.0" });
  expect(res.status).toBe(200);
  expect(res.headers.get("devsite-update")).toBeNull();
});

test("Caddy may sign a certificate only for a name the node knows @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port });
  const ask = (domain: string) => fetch(`${node.url}/tls-allowed?domain=${domain}`);
  expect((await ask("web.internal")).status).toBe(200);
  expect((await ask("web.localhost")).status).toBe(200);
  expect((await ask("evil.internal")).status).toBe(403);
  expect((await ask("web.example.com")).status).toBe(403);
});

test("the API answers only at the node's own address, not at a name a web page rebinds to it @devsite-node", async () => {
  const node = await startTestNode();
  const res = await viaNode(node, "evil.example.com", "/status");
  expect(res.status).toBe(421);
});

test("a register with no port is refused, and changes nothing @devsite-node", async () => {
  const node = await startTestNode();
  const res = await fetch(`${node.url}/projects/web`, { method: "PUT", body: "{}" });
  expect(res.status).toBe(400);
  expect((await status(node)).projects).toEqual({});
});

test("a web page's cross-site POST cannot mark a project not live @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port });
  const res = await fetch(`${node.url}/projects/web/stop`, {
    method: "POST",
    headers: { origin: "https://example.com", "content-type": "text/plain" },
    body: JSON.stringify({ port: dev.port }),
  });
  expect(res.status).toBe(421);
  expect((await status(node)).projects.web?.live).toBe(true);
});

test("a dev server that resets mid-response leaves the node running @devsite-node", async () => {
  const node = await startTestNode();
  const dev = createServer((_req, res) => {
    res.writeHead(200, { "content-length": "1000" });
    res.write("partial");
    setTimeout(() => res.socket?.destroy(), 20);
  });
  await new Promise<void>((r) => dev.listen(0, "127.0.0.1", r));
  try {
    await register(node, "web", { port: (dev.address() as AddressInfo).port });
    // The browser side ends with the dev server's reset: it gets no end, only a close.
    await new Promise<void>((resolve) => {
      const req = request(
        { host: "127.0.0.1", port: node.port, headers: { host: "web.internal" } },
        (res) => {
          res.resume();
          res.on("error", () => undefined);
          res.on("close", () => resolve());
        },
      );
      req.on("error", () => resolve());
      req.end();
    });
    expect((await status(node)).projects.web).toBeDefined();
  } finally {
    dev.closeAllConnections();
    await new Promise((r) => dev.close(r));
  }
});

test("the node frees a request to a dev server after its answer, after its browser left, and after the dev server failed @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startFailingDevServer();
  await register(node, "web", { port: dev.port });
  const left = openRequest(node, "web.internal", "/wait");
  await until(() => dev.waits() === 1, 5000);
  await expectOneRequestInMemory(node);
  left.leave();
  await expectNoRequestInMemory(node);
  for (let i = 0; i < 3; i++) {
    expect((await viaNode(node, "web.internal", "/", CLOSE_AFTER_ANSWER)).body).toBe("ok");
  }
  await expectNoRequestInMemory(node);
  expect((await viaNode(node, "web.internal", "/drop", CLOSE_AFTER_ANSWER)).status).toBe(502);
  expect(await openRequest(node, "web.internal", "/cut").ended).toEndWith("partial");
  await expectNoRequestInMemory(node);
}, 60_000);

test("a second node on a taken port exits 1 with a devsite message, not a stack @devsite-node", async () => {
  const node = await startTestNode();
  const [program, args] = nodeCommand(String(node.port));
  const r = spawnSync(program, args, {
    encoding: "utf8",
    env: { ...process.env, DEVSITE_USER_HOME: node.home },
  });
  expect(r.status).toBe(1);
  expect(r.stderr).toBe(
    `devsite node: another process listens on 127.0.0.1:${node.port}; \`lsof -i :${node.port}\` names it\n`,
  );
});

test("an upgrade request for a host that is no project gets a 503 and no API answer @devsite-node", async () => {
  const node = await startTestNode();
  const got = await upgrade(node, `127.0.0.1:${node.port}`, "ping");
  expect(got).toStartWith("HTTP/1.1 503");
});

test("two requests sent at once on one connection get their answers in order @devsite-node", async () => {
  const node = await startTestNode();
  const dev = await startDevServer();
  await register(node, "web", { port: dev.port });
  const got = await new Promise<string>((resolve, reject) => {
    const s = connect({ host: "127.0.0.1", port: node.port }, () => {
      s.write(
        "GET /a HTTP/1.1\r\nHost: web.internal\r\n\r\nGET /b HTTP/1.1\r\nHost: web.internal\r\n\r\n",
      );
    });
    let text = "";
    s.on("data", (d) => {
      text += d;
      if (text.includes("web /b")) {
        s.destroy();
        resolve(text);
      }
    });
    s.on("error", reject);
  });
  expect(got.indexOf("web /a")).toBeGreaterThan(-1);
  expect(got.indexOf("web /a")).toBeLessThan(got.indexOf("web /b"));
});

// A test node inside a stand-in devsite.app, whose launcher records its arguments in `ran`; a marker when `updated`.
async function nodeInApp(updated: boolean) {
  const dir = mkdtempSync(join(tmpdir(), "devsite-after-update-"));
  const macos = join(dir, "devsite.app", "Contents", "MacOS");
  mkdirSync(macos, { recursive: true });
  symlinkSync(nodeCommand("0")[0], join(macos, "devsite"));
  writeFileSync(join(macos, "devsite-app"), `#!/bin/sh\necho "$@" >> "${dir}/ran"\n`, {
    mode: 0o755,
  });
  const support = join(dir, "home", "Library", "Application Support", "devsite");
  mkdirSync(support, { recursive: true });
  if (updated) writeFileSync(join(support, "update-installed"), "");
  const saved = process.env.DEVSITE_TEST_NODE;
  process.env.DEVSITE_TEST_NODE = join(macos, "devsite");
  try {
    await status(await startTestNode(join(dir, "home")));
  } finally {
    if (saved === undefined) delete process.env.DEVSITE_TEST_NODE;
    else process.env.DEVSITE_TEST_NODE = saved;
  }
  return join(dir, "ran");
}

// The node's own start under launchd after an update (ADR 0008).
test("a node in devsite.app that finds the update marker at its start runs devsite-app after-update @devsite-node", async () => {
  const ran = await nodeInApp(true);
  await until(() => existsSync(ran), 3000);
  expect(readFileSync(ran, "utf8")).toBe("after-update\n");
});

test("a node in devsite.app with no update marker runs no launcher at its start @devsite-node", async () => {
  expect(existsSync(await nodeInApp(false))).toBe(false);
});
