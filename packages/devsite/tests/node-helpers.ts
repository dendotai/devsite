// A real node in its own process, on a scratch home and a free loopback port, plus small local HTTP servers that stand in for dev servers.
import { afterEach, expect } from "bun:test";
import { type ChildProcess, spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { type Agent, createServer, request, type Server } from "node:http";
import { type AddressInfo, connect } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

// apps/macos/scripts/test builds it, so the root `bun run test` starts the node it just built.
export const SWIFT_NODE = join(import.meta.dir, "../../../apps/macos/.build/debug/devsite");

// The program and arguments that start a node on the port: DEVSITE_TEST_NODE when set (CI's `app` job names the node in the built app), otherwise the Swift node this repo built.
export function nodeCommand(port: string): [string, string[]] {
  const node = ["node", "--port", port];
  if (process.env.DEVSITE_TEST_NODE) return [process.env.DEVSITE_TEST_NODE, node];
  if (!existsSync(SWIFT_NODE)) {
    throw new Error(
      `no Swift node at ${SWIFT_NODE}: run \`swift build --package-path apps/macos\``,
    );
  }
  return [SWIFT_NODE, node];
}

// pause: SIGSTOP, as a machine that hangs or loses its network: its sockets stay open and it sends nothing. resume: SIGCONT, as that machine coming back.
export type TestNode = {
  url: string;
  port: number;
  home: string;
  pid: number;
  stop: () => Promise<void>;
  pause: () => void;
  // Ends the node with no word to the other nodes, as a crash does.
  kill: () => void;
  resume: () => void;
  // What the node wrote to stderr so far: the lines `node.log` gets.
  log: () => string;
  // The directory of the stand-in tailscale's answers and its whois-calls.
  fakeTailscale: string;
};

const children: ChildProcess[] = [];
// Process groups of the chains startedByAgent spawns.
const groups: number[] = [];
const servers: Server[] = [];
// Upgraded sockets leave a server's connection list, so close() would wait on them.
const tunnels = new Set<import("node:stream").Duplex>();

// Each suite calls this once at its top, so its nodes and dev servers stop after each test.
export function useNodes() {
  afterEach(async () => {
    await Promise.all(children.splice(0).map(stopChild));
    for (const pgid of groups.splice(0)) {
      try {
        process.kill(-pgid, "SIGKILL");
      } catch {}
    }
    for (const s of tunnels) s.destroy();
    tunnels.clear();
    await Promise.all(
      servers.splice(0).map((s) => {
        s.closeAllConnections();
        return new Promise((r) => s.close(r));
      }),
    );
  });
}

function stopChild(child: ChildProcess): Promise<void> {
  if (child.exitCode !== null || child.signalCode !== null) return Promise.resolve();
  return new Promise((resolve) => {
    child.once("exit", () => resolve());
    // A paused node handles SIGTERM only once it runs again.
    child.kill("SIGCONT");
    child.kill("SIGTERM");
  });
}

// The answers the fake tailscale (tests/bin/tailscale) gives this node: `status --json`, `whois --json <ip>` per IP, and a pong to `ping` for each IP in pongs.
export type FakeTailnet = { status: object; whois?: Record<string, object>; pongs?: string[] };

export type TestNodeOptions = {
  tailnet?: FakeTailnet;
  peerPort?: number;
  env?: Record<string, string>;
};

export async function startTestNode(
  home = mkdtempSync(join(tmpdir(), "devsite-home-")),
  { tailnet, peerPort, env = {} }: TestNodeOptions = {},
) {
  const answers = mkdtempSync(join(tmpdir(), "devsite-tailnet-"));
  if (tailnet !== undefined) {
    writeFileSync(join(answers, "status.json"), JSON.stringify(tailnet.status));
    for (const [ip, who] of Object.entries(tailnet.whois ?? {})) {
      writeFileSync(join(answers, `whois-${ip}.json`), JSON.stringify(who));
    }
    for (const ip of tailnet.pongs ?? []) writeFileSync(join(answers, `pong-${ip}`), "");
  }
  const [program, args] = nodeCommand("0");
  const child = spawn(program, args, {
    env: {
      ...process.env,
      DEVSITE_USER_HOME: home,
      DEVSITE_FAKE_TAILSCALE: answers,
      ...(peerPort === undefined ? {} : { DEVSITE_PEER_PORT: String(peerPort) }),
      ...env,
    },
    stdio: ["ignore", "pipe", "pipe"],
  });
  children.push(child);
  let log = "";
  child.stderr?.on("data", (d) => {
    log += d;
    process.stderr.write(d);
  });
  const port = await new Promise<number>((resolve, reject) => {
    let out = "";
    child.stdout?.on("data", (d) => {
      out += d;
      const m = out.match(/listening on 127\.0\.0\.1:(\d+)/);
      if (m) resolve(Number(m[1]));
    });
    child.once("exit", (code) => reject(new Error(`the devsite node exited ${code}: ${out}`)));
  });
  const node: TestNode = {
    url: `http://127.0.0.1:${port}`,
    port,
    home,
    pid: child.pid ?? 0,
    stop: () => stopChild(child),
    pause: () => child.kill("SIGSTOP"),
    kill: () => child.kill("SIGKILL"),
    resume: () => child.kill("SIGCONT"),
    log: () => log,
    fakeTailscale: answers,
  };
  return node;
}

// A dev server: answers each request with `<name> <path>`, and echoes each WebSocket-style upgrade back as raw bytes.
export async function startDevServer(name = "web", onPort = 0) {
  const server = createServer((req, res) => {
    res.setHeader("content-type", "text/plain");
    res.end(`${name} ${req.url} host=${req.headers.host}`);
  });
  server.on("upgrade", (_req, socket) => {
    tunnels.add(socket);
    socket.write(
      "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n\r\n",
    );
    socket.on("data", (d) => socket.write(d));
  });
  servers.push(server);
  await new Promise<void>((r) => server.listen(onPort, "127.0.0.1", r));
  const port = (server.address() as AddressInfo).port;
  return {
    port,
    close: () =>
      new Promise<void>((r) => {
        server.closeAllConnections();
        server.close(() => r());
      }),
  };
}

// A dev server in a process of its own, as `bun dev` runs one: crash() ends it with no stop request.
export async function startDevServerProcess(
  name: string,
): Promise<{ port: number; pid: number; crash: () => Promise<void> }> {
  const child = spawn(
    process.execPath,
    [
      "-e",
      `const s = Bun.serve({ port: 0, hostname: "127.0.0.1", fetch: () => new Response("${name}") }); console.log("port " + s.port);`,
    ],
    { stdio: ["ignore", "pipe", "inherit"] },
  );
  children.push(child);
  const port = await new Promise<number>((resolve, reject) => {
    let out = "";
    child.stdout?.on("data", (d) => {
      out += d;
      const m = out.match(/port (\d+)\n/);
      if (m) resolve(Number(m[1]));
    });
    child.once("exit", (code) => reject(new Error(`the dev server exited ${code}: ${out}`)));
  });
  const ended = new Promise<void>((r) => child.once("exit", () => r()));
  return {
    port,
    pid: child.pid ?? 0,
    crash: () => {
      child.kill("SIGKILL");
      return ended;
    },
  };
}

// A request to the node as Caddy sends it: the visited host in the Host header. agent: Caddy's pool of kept connections, for a burst larger than the node's listen queue.
export function viaNode(
  node: TestNode,
  host: string,
  path = "/",
  send: { method?: string; headers?: Record<string, string>; body?: string; agent?: Agent } = {},
): Promise<{ status: number; body: string; headers: Record<string, unknown> }> {
  return new Promise((resolve, reject) => {
    const req = request(
      {
        host: "127.0.0.1",
        port: node.port,
        path,
        method: send.method,
        headers: { ...send.headers, host },
        agent: send.agent,
      },
      (res) => {
        let body = "";
        res.on("data", (c) => {
          body += c;
        });
        res.on("end", () => resolve({ status: res.statusCode ?? 0, body, headers: res.headers }));
      },
    );
    req.on("error", reject);
    req.end(send.body);
  });
}

// A browser's request to the node that the test ends itself: leave() closes its connection, and ended resolves to the bytes it got once the connection is closed, by either side.
export function openRequest(node: TestNode, host: string, path: string) {
  const socket = connect({ host: "127.0.0.1", port: node.port });
  let got = "";
  socket.on("data", (d) => {
    got += d;
  });
  const ended = new Promise<string>((r) => socket.once("close", () => r(got)));
  socket.on("error", () => {});
  socket.write(`GET ${path} HTTP/1.1\r\nHost: ${host}\r\n\r\n`);
  return { leave: () => socket.destroy(), ended };
}

// A dev server that answers `ok`, except at 3 paths: /wait gets no answer, at /drop it closes the connection with no answer, and at /cut in the middle of one. waits: the /wait requests it got.
export async function startFailingDevServer() {
  let waits = 0;
  const server = createServer((req, res) => {
    if (req.url === "/wait") {
      waits += 1;
    } else if (req.url === "/drop") {
      req.socket.destroy();
    } else if (req.url === "/cut") {
      res.writeHead(200, { "content-length": "1000" });
      res.write("partial");
      setTimeout(() => res.socket?.destroy(), 20);
    } else {
      res.end("ok");
    }
  });
  servers.push(server);
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  return { port: (server.address() as AddressInfo).port, waits: () => waits };
}

// The node's classes that live as long as one request or one browser connection.
const REQUEST_CLASSES = ["AnswerHandler", "Exchange", "RequestHandler"];

// How many objects of each request class the node holds, as macOS's `heap` counts them; a class with none is left out.
async function requestObjects(node: TestNode): Promise<Record<string, number>> {
  const heap = Bun.spawn(["heap", String(node.pid)], { stdout: "pipe", stderr: "pipe" });
  const [out, err] = await Promise.all([
    new Response(heap.stdout).text(),
    new Response(heap.stderr).text(),
  ]);
  if ((await heap.exited) !== 0) throw new Error(`heap failed: ${err}`);
  const counts: Record<string, number> = {};
  // A row is: count, bytes, average, class name, type, binary.
  for (const [, count, name] of out.matchAll(/^ *(\d+) +\d+ +[\d.]+ +(\w+) +Swift /gm)) {
    if (name !== undefined && REQUEST_CLASSES.includes(name)) counts[name] = Number(count);
  }
  return counts;
}

// A request with no such header leaves its connection open, and the node then keeps the connection's handler, which the tests of the node's memory count.
export const CLOSE_AFTER_ANSWER = { headers: { connection: "close" } };

// The node closes a connection a moment after its answer, so a count that differs is read again.
async function expectRequestObjects(node: TestNode, expected: Record<string, number>) {
  let held = await requestObjects(node);
  for (let i = 0; i < 4 && !Bun.deepEquals(held, expected); i++) {
    await Bun.sleep(200);
    held = await requestObjects(node);
  }
  expect(held).toEqual(expected);
}

// With one request open, the node holds one object of each class, so a renamed class fails here and never passes as freed memory.
export const expectOneRequestInMemory = (node: TestNode) =>
  expectRequestObjects(node, { AnswerHandler: 1, Exchange: 1, RequestHandler: 1 });

export const expectNoRequestInMemory = (node: TestNode) => expectRequestObjects(node, {});

export function register(
  node: TestNode,
  name: string,
  body: { port: number; folder?: string; project?: string; devsiteVersion?: string; pid?: number },
) {
  return fetch(`${node.url}/projects/${name}`, {
    method: "PUT",
    ...CLOSE_AFTER_ANSWER,
    body: JSON.stringify({ folder: "/Users/me/Projects/web", ...body }),
  });
}

export async function status(node: TestNode) {
  const res = await fetch(`${node.url}/status`);
  return (await res.json()) as {
    version: string;
    projects: Record<string, { live: boolean; port: number; folder: string; lastUsed: string }>;
  };
}

// A raw upgrade request, as Caddy forwards the browser's HMR WebSocket; returns what comes back after the bytes sent.
export function upgrade(node: TestNode, host: string, send: string): Promise<string> {
  return new Promise((resolve, reject) => {
    const s = connect({ host: "127.0.0.1", port: node.port }, () => {
      s.write(
        `GET /hmr HTTP/1.1\r\nHost: ${host}\r\nConnection: Upgrade\r\nUpgrade: websocket\r\n\r\n`,
      );
    });
    let got = "";
    s.on("data", (d) => {
      got += d;
      if (got.includes("\r\n\r\n") && !got.includes(send)) s.write(send);
      if (got.includes(send)) {
        s.destroy();
        resolve(got);
      }
    });
    s.on("error", reject);
    s.on("close", () => resolve(got));
  });
}

// A process started as an agent starts `cd <folder> && bun run dev`: perl stands in for the agent, a program that is neither a shell nor a package manager, and the chain has no terminal. pid: the process the dev script runs, as the plugin's dev server; folder: the real path, as lsof gives it.
export async function startedByAgent(): Promise<{ pid: number; folder: string }> {
  const folder = realpathSync(mkdtempSync(join(tmpdir(), "devsite-app-")));
  writeFileSync(join(folder, "package.json"), JSON.stringify({ scripts: { dev: "bun leaf.mjs" } }));
  writeFileSync(
    join(folder, "leaf.mjs"),
    "console.log(process.pid);\nsetInterval(() => {}, 1e6);\n",
  );
  const child = spawn("perl", ["-e", "system($ARGV[0])", `cd '${folder}' && bun run dev`], {
    detached: true,
    stdio: ["ignore", "pipe", "inherit"],
  });
  if (child.pid !== undefined) groups.push(child.pid);
  const pid = await new Promise<number>((resolve, reject) => {
    let out = "";
    child.stdout?.on("data", (d) => {
      out += d;
      const m = out.match(/^(\d+)\n/m);
      if (m) resolve(Number(m[1]));
    });
    child.once("exit", (code) => reject(new Error(`the chain exited ${code}: ${out}`)));
  });
  return { pid, folder };
}

// The program a test node runs from, as the node reports it in GET /status `runtime`.
export const testNodeProgram = () => nodeCommand("0")[0];

// The header each call between nodes carries, with the protocol number.
export const PROTOCOL_HEADER = "devsite-protocol";

// The receiving node serves a request with this header from its own projects only.
export const RELAYED_HEADER = "devsite-relayed";

// A node whose peer port another program holds on its Tailscale IP listens on the first free port of these instead, so every node can find it with no lookup service (#127).
export const fallbackPorts = (port: number) => [1, 2, 3, 4].map((i) => port + i);

// devsite.d as devsite.app's setup writes it: guard.caddy and node.caddy in dir, from the devsite program. page: the text in place of the "node not running" page.
export function writeCaddyFiles(dir: string, page?: string) {
  const pageArgs: string[] = [];
  if (page !== undefined) {
    const file = join(mkdtempSync(join(tmpdir(), "devsite-page-")), "page.html");
    writeFileSync(file, page);
    pageArgs.push("--page", file);
  }
  const r = spawnSync(testNodeProgram(), ["caddy-files", dir, ...pageArgs], { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`devsite caddy-files failed: ${r.stderr}`);
}
