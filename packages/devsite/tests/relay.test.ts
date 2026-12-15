// The relay (#109): a request to this machine's node for a name live on the other machine goes over HTTPS to that machine's Caddy, checked against this machine's CA root. A local HTTPS server signed by a test CA stands in for the other machine's Caddy and proxies to its node, and a mock of this machine's Caddy admin API gives the root.
import { afterEach, beforeAll, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { Agent, createServer, get, type IncomingMessage, request, type Server } from "node:http";
import { createSecureServer, type Http2SecureServer } from "node:http2";
import { type AddressInfo, connect, createServer as createTcpServer, type Socket } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { RELAYED_HEADER } from "../src/node-api";
import {
  CLOSE_AFTER_ANSWER,
  expectNoRequestInMemory,
  expectOneRequestInMemory,
  openRequest,
  register,
  startDevServer,
  startedByAgent,
  startFailingDevServer,
  type TestNode,
  upgrade,
  useNodes,
  viaNode,
} from "./node-helpers";
import { until } from "./takeover-helpers";
import { freePort, OTHER_MACHINE, THIS_MACHINE, twoMachines } from "./two-machines";

useNodes();

// An upgrade request as it arrived, written again for the next hop, as Caddy does, which then carries the raw bytes both ways.
function requestHead(req: IncomingMessage): string {
  const lines = [`${req.method} ${req.url} HTTP/${req.httpVersion}`];
  for (let i = 0; i < req.rawHeaders.length; i += 2) {
    lines.push(`${req.rawHeaders[i]}: ${req.rawHeaders[i + 1]}`);
  }
  return `${lines.join("\r\n")}\r\n\r\n`;
}

type Ca = { root: string; leaf: string; leafKey: string };
const cas: { shared: Ca; other: Ca } = {
  shared: { root: "", leaf: "", leafKey: "" },
  other: { root: "", leaf: "", leafKey: "" },
};

// A CA root and a leaf for web.internal that it signs, as each machine's Caddy holds them.
function makeCa(cn: string): Ca {
  const dir = mkdtempSync(join(tmpdir(), "devsite-relay-pki-"));
  const openssl = (args: string[]) => {
    const r = spawnSync("openssl", args, { cwd: dir, encoding: "utf8" });
    if (r.status !== 0) throw new Error(`openssl ${args.join(" ")}: ${r.stderr}`);
  };
  openssl(
    ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2", "-subj", `/CN=${cn}`].concat([
      "-keyout",
      "root.key",
      "-out",
      "root.crt",
    ]),
  );
  openssl(
    ["req", "-newkey", "rsa:2048", "-nodes", "-subj", "/CN=web.internal"].concat([
      "-keyout",
      "leaf.key",
      "-out",
      "leaf.csr",
    ]),
  );
  // Every leaf Caddy issues carries the server-auth key usage, which macOS requires of a TLS server certificate.
  writeFileSync(
    join(dir, "san.ext"),
    "subjectAltName=DNS:web.internal\nextendedKeyUsage=serverAuth\n",
  );
  openssl(
    ["x509", "-req", "-in", "leaf.csr", "-CA", "root.crt", "-CAkey", "root.key"].concat([
      "-CAcreateserial",
      "-days",
      "2",
      "-extfile",
      "san.ext",
      "-out",
      "leaf.crt",
    ]),
  );
  const read = (f: string) => readFileSync(join(dir, f), "utf8");
  return { root: read("root.crt"), leaf: read("leaf.crt"), leafKey: read("leaf.key") };
}

beforeAll(() => {
  cas.shared = makeCa("Test Root");
  cas.other = makeCa("Other Root");
});

const servers: Server[] = [];
const caddys: Http2SecureServer[] = [];
const sockets = new Set<Socket>();

afterEach(async () => {
  for (const s of sockets) s.destroy();
  sockets.clear();
  await Promise.all([
    ...servers.splice(0).map((s) => {
      s.closeAllConnections();
      return new Promise((r) => s.close(r));
    }),
    ...caddys.splice(0).map((s) => new Promise((r) => s.close(r))),
  ]);
});

// Headers that name one connection: HTTP/2 refuses them in an answer.
const HOP_BY_HOP = new Set(["connection", "keep-alive", "proxy-connection", "transfer-encoding"]);

// This machine's Caddy admin API, as GET /pki/ca/local answers with the local CA's root.
async function adminWithRoot(root: string): Promise<string> {
  const s = createServer((req, res) => {
    if (req.url !== "/pki/ca/local") {
      res.statusCode = 404;
      res.end();
      return;
    }
    res.setHeader("content-type", "application/json");
    res.end(JSON.stringify({ id: "local", root_certificate: root }));
  });
  servers.push(s);
  await new Promise<void>((r) => s.listen(0, "127.0.0.1", r));
  return `http://127.0.0.1:${(s.address() as AddressInfo).port}`;
}

// The other machine's Caddy at ::1: TLS with `ca`'s leaf over HTTP/2 or HTTP/1.1, as Caddy offers both, with 10 streams on one connection where Caddy allows 250, so a test's burst passes the limit, then every request and upgrade to that machine's node with its Host header, as devsite's route does. `connections` counts the TLS connections it took.
async function otherCaddy(port: number, ca: Ca, node: TestNode) {
  let connections = 0;
  // Caddy keeps its connections to the node, so a burst stays inside the node's listen queue.
  const toNode = new Agent({ keepAlive: true, maxSockets: 50 });
  let itself = false;
  const own = new Set<Socket>();
  const options = {
    cert: ca.leaf,
    key: ca.leafKey,
    allowHTTP1: true,
    settings: { maxConcurrentStreams: 10 },
  };
  const s = createSecureServer(options, (req, res) => {
    if (itself) {
      res.end(`caddy ${req.url}`);
      return;
    }
    const headers: Record<string, string | string[] | undefined> = {};
    for (const [name, value] of Object.entries(req.headers)) {
      if (!name.startsWith(":")) headers[name] = value;
    }
    headers.host = req.headers[":authority"] ?? req.headers.host;
    const up = request(
      {
        host: "127.0.0.1",
        port: node.port,
        method: req.method,
        path: req.url,
        headers,
        agent: toNode,
      },
      (r) => {
        const back = Object.entries(r.headers).filter(([name]) => !HOP_BY_HOP.has(name));
        res.writeHead(r.statusCode ?? 502, Object.fromEntries(back));
        r.pipe(res);
        // An answer cut in the middle ends the stream, as Caddy does.
        r.on("close", () => {
          if (!r.complete) res.destroy();
        });
      },
    );
    up.on("error", () => res.destroy());
    req.pipe(up);
  });
  s.on("upgrade", (req, socket: Socket, head: Buffer) => {
    sockets.add(socket);
    const up = connect({ host: "127.0.0.1", port: node.port }, () => {
      up.write(requestHead(req));
      if (head.length > 0) up.write(head);
      socket.pipe(up).pipe(socket);
    });
    sockets.add(up);
    up.on("error", () => socket.destroy());
    socket.on("error", () => up.destroy());
  });
  s.on("secureConnection", (socket: Socket) => {
    connections += 1;
    sockets.add(socket);
    own.add(socket);
  });
  s.on("close", () => toNode.destroy());
  caddys.push(s);
  await new Promise<void>((r) => s.listen(port, "::1", r));
  // answerItself: from now on it answers each request itself, with no node behind it.
  return {
    connections: () => connections,
    answerItself: () => {
      itself = true;
    },
    // closeConnections: it closes each TLS connection it holds, as Caddy does after 5 idle minutes.
    closeConnections: () => {
      for (const socket of own) socket.destroy();
      own.clear();
    },
  };
}

// Two machines whose Caddys share one port; the other machine's Caddy serves a leaf of `served` (null: no Caddy answers there), and this machine's Caddy holds the shared root.
async function relayMachines(served: Ca | null = cas.shared) {
  const caddyPort = await freePort();
  const admin = await adminWithRoot(cas.shared.root);
  const env = { DEVSITE_PEER_CADDY_PORT: String(caddyPort) };
  const machines = await twoMachines({
    hereEnv: { ...env, DEVSITE_CADDY_ADMIN: admin },
    thereEnv: env,
  });
  const caddy = served === null ? null : await otherCaddy(caddyPort, served, machines.there);
  return { ...machines, caddy };
}

test("a request for a name live on the other machine returns that machine's dev server's answer @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const res = await viaNode(here, "web.internal", "/src/main.ts");
  expect(res).toMatchObject({ status: 200, body: "web /src/main.ts host=web.internal" });
});

test("a page's 300 requests, 50 at a time, for a name live on the other machine share one connection to its Caddy past its stream limit, and each gets its answer @devsite-node", async () => {
  const { here, there, caddy } = await relayMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const paths = Array.from({ length: 300 }, (_, i) => `/src/module-${i}.ts`);
  const agent = new Agent({ keepAlive: true, maxSockets: 50 });
  const answers = await Promise.all(
    paths.map((path) => viaNode(here, "web.internal", path, { agent })),
  ).finally(() => agent.destroy());
  const wrong = answers.filter((a, i) => a.body !== `web ${paths[i]} host=web.internal`);
  expect(wrong).toEqual([]);
  expect(caddy?.connections()).toBe(1);
}, 30_000);

test("a page that loads for longer than 5 s through the other machine gets every answer while that machine's node answers no question @devsite-node", async () => {
  const { here, there, caddy } = await relayMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await viaNode(here, "web.internal", "/first")).status).toBe(200);
  // As when a page's burst keeps that node's loop too busy to answer in time.
  caddy?.answerItself();
  there.kill();
  for (let i = 0; i < 7; i++) {
    await Bun.sleep(1000);
    expect((await viaNode(here, "web.internal", `/m${i}`)).body).toBe(`caddy /m${i}`);
  }
}, 30_000);

test("6 answers of 4 MB at once for a name live on the other machine each come through whole @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const big = "x".repeat(4 * 1024 * 1024);
  const server = createServer((_req, res) => res.end(big));
  servers.push(server);
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  await register(there, "web", { port: (server.address() as AddressInfo).port });
  const answers = await Promise.all(
    Array.from({ length: 6 }, (_, i) => viaNode(here, "web.internal", `/deps/${i}.js`)),
  );
  expect(answers.map((a) => a.body.length)).toEqual(Array(6).fill(big.length));
}, 30_000);

test("after the other machine's Caddy closes the relay's connection, the next request opens one new connection @devsite-node", async () => {
  const { here, there, caddy } = await relayMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await viaNode(here, "web.internal", "/a")).body).toBe("web /a host=web.internal");
  caddy?.closeConnections();
  await Bun.sleep(200);
  expect((await viaNode(here, "web.internal", "/b")).body).toBe("web /b host=web.internal");
  expect(caddy?.connections()).toBe(2);
});

test("HMR: a WebSocket upgrade for a name live on the other machine reaches its dev server @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const got = await upgrade(here, "web.internal", "ping");
  expect(got).toStartWith("HTTP/1.1 101 Switching Protocols");
  expect(got).toEndWith("ping");
});

test("the other machine's Caddy with a certificate from another CA root gets no request: the answer names that machine and the fix @devsite-node", async () => {
  const { here, there } = await relayMachines(cas.other);
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const res = await viaNode(here, "web.internal");
  expect(res.status).toBe(502);
  expect(res.body).toContain("Mac mini");
  expect(res.body).toContain("devsite ca export");
  expect(res.body).not.toContain("web /");
});

test("the other machine's Caddy does not answer: the answer names that machine and the address asked @devsite-node", async () => {
  const { here, there } = await relayMachines(null);
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const res = await viaNode(here, "web.internal");
  expect(res.status).toBe(502);
  expect(res.body).toContain(
    "web.internal runs on Mac mini, and its Caddy does not answer at [::1]:",
  );
});

test("a name live on no machine shows the offline page with where it last ran on the other machine @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const dev = await startDevServer();
  const started = await startedByAgent();
  await register(there, "web", {
    port: dev.port,
    folder: join(there.home, "Projects", "acme-web"),
    project: "@acme/web",
    pid: started.pid,
  });
  await dev.close();
  const page = await viaNode(here, "web.internal");
  expect(page.status).toBe(503);
  expect(page.body).toContain("<dt>last ran in</dt><dd>~/Projects/acme-web</dd>");
  expect(page.body).toContain(
    `<dt>started with</dt><dd>cd ${started.folder} &#38;&#38; bun run dev</dd>`,
  );
  expect(page.body).toContain("<dt>on</dt><dd>Mac mini</dd>");
  expect(page.body).toContain("<dt>live</dt><dd>no</dd>");
  expect(page.body).toContain("<span>@acme/web</span>");
});

test("the node's log line for the first offline page of a name says the other machine does not have it live @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  await dev.close();
  expect((await viaNode(here, "web.internal")).status).toBe(503);
  expect(here.log()).toContain(
    "503 offline page for / at web.internal (Mac mini does not have web live); the next ones are not logged until web is live",
  );
});

test("the node's log line for the first offline page of a name says the other machine's node did not take the call @devsite-node", async () => {
  const { here, there } = await relayMachines();
  there.kill();
  expect((await viaNode(here, "web.internal")).status).toBe(404);
  expect(here.log()).toContain(
    "404 offline page for / at web.internal (Mac mini refused the call); the next ones are not logged until web is live",
  );
});

test("two questions from this machine within 60 s run tailscale whois once on the other machine @devsite-node", async () => {
  const { here, there } = await relayMachines();
  expect((await viaNode(here, "nope.internal")).status).toBe(404);
  expect((await viaNode(here, "nope.internal")).status).toBe(404);
  const calls = readFileSync(join(there.fakeTailscale, "whois-calls"), "utf8").trim().split("\n");
  // On loopback a call comes from the address it goes to.
  expect(calls).toEqual([OTHER_MACHINE.ip]);
});

test("Caddy may sign a certificate for a name the other machine knows, so the phone reaches it through this machine @devsite-node", async () => {
  const { here, there } = await relayMachines();
  await register(there, "web", { port: 1 });
  const allowed = (d: string) => fetch(`${here.url}/tls-allowed?domain=${d}`);
  expect((await allowed("web.internal")).status).toBe(200);
  expect((await allowed("nope.internal")).status).toBe(403);
});

test("a relayed request is never relayed again, so two nodes never send one request back and forth @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const dev = await startDevServer();
  await register(here, "web", { port: dev.port });
  const res = await viaNode(there, "web.internal", "/", { headers: { [RELAYED_HEADER]: "1" } });
  expect(res.status).toBe(404);
  expect(res.body).not.toContain("web /");
});

test("a POST body reaches the other machine's dev server whole @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const echo = createServer(async (req, res) => {
    let body = "";
    for await (const chunk of req) body += chunk;
    res.end(`${req.method} ${body}`);
  });
  servers.push(echo);
  await new Promise<void>((r) => echo.listen(0, "127.0.0.1", r));
  await register(there, "web", { port: (echo.address() as AddressInfo).port });
  const sent = "x".repeat(200_000);
  const res = await viaNode(here, "web.internal", "/api", { method: "POST", body: sent });
  expect(res.status).toBe(200);
  expect(res.body).toBe(`POST ${sent}`);
});

test("an answer that takes 12 s comes through, also on a connection that an earlier request opened @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const slow = createServer((req, res) => {
    setTimeout(() => res.end("slow"), req.url === "/slow" ? 12_000 : 0);
  });
  servers.push(slow);
  await new Promise<void>((r) => slow.listen(0, "127.0.0.1", r));
  await register(there, "web", { port: (slow.address() as AddressInfo).port });
  expect((await viaNode(here, "web.internal")).status).toBe(200);
  expect(await viaNode(here, "web.internal", "/slow")).toMatchObject({ status: 200, body: "slow" });
}, 30_000);

test("the other machine's Caddy accepts the connection and then says nothing: the answer names that machine after 2.5 s @devsite-node", async () => {
  const caddyPort = await freePort();
  const env = { DEVSITE_PEER_CADDY_PORT: String(caddyPort) };
  const { here, there } = await twoMachines({
    hereEnv: { ...env, DEVSITE_CADDY_ADMIN: await adminWithRoot(cas.shared.root) },
    thereEnv: env,
  });
  const silent = createTcpServer((s) => {
    sockets.add(s);
  });
  await new Promise<void>((r) => silent.listen(caddyPort, "::1", r));
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const start = Date.now();
  const res = await viaNode(here, "web.internal").finally(() => silent.close());
  expect(Date.now() - start).toBeLessThan(5000);
  expect(res.status).toBe(502);
  expect(res.body).toContain("its Caddy does not answer at [::1]:");
}, 30_000);

// The network between the relay and the other machine's Caddy: lose() drops everything from then on and closes nothing, as when a machine crashes or loses its network.
async function network(port: number, to: number) {
  let lost = false;
  const pass = (from: Socket, into: Socket) => {
    sockets.add(from);
    from.on("data", (d) => {
      if (!lost) into.write(d);
    });
    from.on("close", () => {
      if (!lost) into.destroy();
    });
    from.on("error", () => {});
  };
  const s = createTcpServer((near) => {
    const far = connect({ host: "::1", port: to });
    pass(near, far);
    pass(far, near);
  });
  await new Promise<void>((r) => s.listen(port, "::1", r));
  return {
    lose: () => {
      lost = true;
    },
    close: () => s.close(),
  };
}

test("the other machine crashes or loses its network: a relayed request that waits on it ends with the page that names it, and the next request reaches it once it is back @devsite-node", async () => {
  const [linePort, caddyPort] = [await freePort(), await freePort()];
  const { here, there } = await twoMachines({
    hereEnv: {
      DEVSITE_PEER_CADDY_PORT: String(linePort),
      DEVSITE_CADDY_ADMIN: await adminWithRoot(cas.shared.root),
      DEVSITE_RELAY_SILENCE_MS: "300",
    },
  });
  await otherCaddy(caddyPort, cas.shared, there);
  const line = await network(linePort, caddyPort);
  const slow = createServer((req, res) => {
    setTimeout(() => res.end("built"), req.url === "/slow" ? 1500 : 0);
  });
  servers.push(slow);
  await new Promise<void>((r) => slow.listen(0, "127.0.0.1", r));
  await register(there, "web", { port: (slow.address() as AddressInfo).port });
  // A build longer than the silence limit: the machine still answers the PING.
  expect((await viaNode(here, "web.internal", "/slow")).body).toBe("built");
  const page = viaNode(here, "web.internal", "/slow");
  await Bun.sleep(200);
  line.lose();
  const start = Date.now();
  const res = await page;
  expect(Date.now() - start).toBeLessThan(1300);
  expect(res.status).toBe(502);
  expect(res.body).toContain(
    "web.internal runs on Mac mini, and its Caddy does not answer at [::1]:",
  );
  line.close();
  const back = await network(linePort, caddyPort);
  expect((await viaNode(here, "web.internal")).body).toBe("built");
  back.close();
}, 20_000);

// The other machine's heartbeat connection to this machine's node, which it closes before it sleeps.
async function openHeartbeats(peerPort: number): Promise<IncomingMessage> {
  const heartbeats = await new Promise<IncomingMessage>((resolve, reject) => {
    get(
      {
        host: THIS_MACHINE.ip,
        port: peerPort,
        path: "/heartbeats",
        headers: { "devsite-protocol": "1" },
      },
      resolve,
    ).on("error", reject);
  });
  expect(heartbeats.statusCode).toBe(200);
  return heartbeats;
}

test("the other machine closes its heartbeat connection, as before it sleeps: a relayed request that waits on it ends at once with the page that names it @devsite-node", async () => {
  const { here, there, peerPort } = await relayMachines();
  const dev = await startFailingDevServer();
  await register(there, "web", { port: dev.port });
  const heartbeats = await openHeartbeats(peerPort);
  const page = viaNode(here, "web.internal", "/wait");
  await until(() => dev.waits() === 1, 5000);
  const closed = Date.now();
  heartbeats.destroy();
  const res = await page;
  expect(Date.now() - closed).toBeLessThan(1000);
  expect(res.status).toBe(502);
  expect(res.body).toBe(
    "devsite: web.internal runs on Mac mini, which went to sleep or stopped its devsite node.\n",
  );
});

test("the node frees a relayed request after its answer and after its browser left @devsite-node", async () => {
  const { here, there } = await relayMachines();
  const dev = await startFailingDevServer();
  await register(there, "web", { port: dev.port });
  const left = openRequest(here, "web.internal", "/wait");
  await until(() => dev.waits() === 1, 5000);
  await expectOneRequestInMemory(here);
  left.leave();
  await expectNoRequestInMemory(here);
  for (let i = 0; i < 3; i++) {
    expect((await viaNode(here, "web.internal", "/", CLOSE_AFTER_ANSWER)).body).toBe("ok");
  }
  await expectNoRequestInMemory(here);
}, 60_000);

test("the node frees a relayed request after the other machine's Caddy closed the connection, after an answer cut in the middle, and after that machine went to sleep @devsite-node", async () => {
  const { here, there, caddy, peerPort } = await relayMachines();
  const dev = await startFailingDevServer();
  await register(there, "web", { port: dev.port });
  const closed = viaNode(here, "web.internal", "/wait", CLOSE_AFTER_ANSWER);
  await until(() => dev.waits() === 1, 5000);
  caddy?.closeConnections();
  expect((await closed).status).toBe(502);
  expect(await openRequest(here, "web.internal", "/cut").ended).toContain("partial");
  await expectNoRequestInMemory(here);
  const heartbeats = await openHeartbeats(peerPort);
  const slept = viaNode(here, "web.internal", "/wait", CLOSE_AFTER_ANSWER);
  await until(() => dev.waits() === 2, 5000);
  heartbeats.destroy();
  expect((await slept).body).toContain("which went to sleep");
  await expectNoRequestInMemory(here);
}, 60_000);
