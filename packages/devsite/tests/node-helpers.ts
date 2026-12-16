// A real node in its own process, on a scratch home and a free loopback port, plus small local HTTP servers that stand in for dev servers: for the tests that the npm package and the node work together. The node's own tests run in Swift (apps/macos/Tests/DevsiteNodeTests, ADR 0006).
import { afterEach } from "bun:test";
import { type ChildProcess, spawn, spawnSync } from "node:child_process";
import { existsSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer, request, type Server } from "node:http";
import type { AddressInfo } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";

// apps/macos/scripts/e2e builds it, so the root `bun run e2e` starts the node it just built.
const SWIFT_NODE = join(import.meta.dir, "../../../apps/macos/.build/debug/devsite");

// The devsite program: DEVSITE_TEST_NODE when set (CI's e2e job names the node in the built app), otherwise the Swift one this repo built.
function devsiteProgram(): string {
  if (process.env.DEVSITE_TEST_NODE) return process.env.DEVSITE_TEST_NODE;
  if (!existsSync(SWIFT_NODE)) {
    throw new Error(
      `no Swift node at ${SWIFT_NODE}: run \`swift build --package-path apps/macos\``,
    );
  }
  return SWIFT_NODE;
}

export type TestNode = { url: string; port: number; home: string };

const children: ChildProcess[] = [];
const servers: Server[] = [];

// Each suite calls this once at its top, so its nodes and dev servers stop after each test.
export function useNodes() {
  afterEach(async () => {
    await Promise.all(children.splice(0).map(stopChild));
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
    child.kill("SIGTERM");
  });
}

// env: what the node's process gets on top of tests/setup.ts.
export async function startTestNode(env: Record<string, string> = {}): Promise<TestNode> {
  const home = mkdtempSync(join(tmpdir(), "devsite-home-"));
  const child = spawn(devsiteProgram(), ["node", "--port", "0"], {
    env: { ...process.env, DEVSITE_USER_HOME: home, ...env },
    stdio: ["ignore", "pipe", "inherit"],
  });
  children.push(child);
  const port = await new Promise<number>((resolve, reject) => {
    let out = "";
    child.stdout?.on("data", (d) => {
      out += d;
      const m = out.match(/listening on 127\.0\.0\.1:(\d+)/);
      if (m) resolve(Number(m[1]));
    });
    child.once("exit", (code) => reject(new Error(`the devsite node exited ${code}: ${out}`)));
  });
  return { url: `http://127.0.0.1:${port}`, port, home };
}

// A server on a free port of 127.0.0.1 that stops after the test; resolves to the port.
export async function listen(server: Server): Promise<number> {
  servers.push(server);
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  return (server.address() as AddressInfo).port;
}

// A dev server: answers each request with `<name> <path>`.
export async function startDevServer(name = "web") {
  const port = await listen(createServer((req, res) => res.end(`${name} ${req.url}`)));
  return { port };
}

export async function until(check: () => Promise<boolean>, ms: number): Promise<void> {
  const start = Date.now();
  while (!(await check())) {
    if (Date.now() - start > ms) throw new Error(`not within ${ms} ms`);
    await Bun.sleep(20);
  }
}

// A request to the node as Caddy sends it: the visited host in the Host header.
export function viaNode(node: TestNode, host: string): Promise<{ status: number; body: string }> {
  return new Promise((resolve, reject) => {
    const req = request({ host: "127.0.0.1", port: node.port, headers: { host } }, (res) => {
      let body = "";
      res.on("data", (c) => {
        body += c;
      });
      res.on("end", () => resolve({ status: res.statusCode ?? 0, body }));
    });
    req.on("error", reject);
    req.end();
  });
}

export function register(node: TestNode, name: string, body: { port: number; folder: string }) {
  return fetch(`${node.url}/projects/${name}`, { method: "PUT", body: JSON.stringify(body) });
}

export async function status(node: TestNode) {
  const res = await fetch(`${node.url}/status`);
  return (await res.json()) as {
    version: string;
    projects: Record<string, { live: boolean; port: number; folder: string; lastUsed: string }>;
  };
}

// devsite.d as devsite.app's setup writes it: guard.caddy and node.caddy in dir, from the devsite program. page: the text in place of the "node not running" page.
export function writeCaddyFiles(dir: string, page?: string) {
  const pageArgs: string[] = [];
  if (page !== undefined) {
    const file = join(mkdtempSync(join(tmpdir(), "devsite-page-")), "page.html");
    writeFileSync(file, page);
    pageArgs.push("--page", file);
  }
  const r = spawnSync(devsiteProgram(), ["caddy-files", dir, ...pageArgs], { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`devsite caddy-files failed: ${r.stderr}`);
}
