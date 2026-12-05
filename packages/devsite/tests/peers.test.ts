// Nodes on two machines of one tailnet (#66): how they find each other, and the start a live name on another machine refuses. tests/two-machines.ts sets up the two machines.
import { expect, test } from "bun:test";
import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { createServer as createNetServer } from "node:net";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  fallbackPorts,
  nodeCommand,
  register,
  startDevServer,
  startTestNode,
  status,
  useNodes,
} from "./node-helpers";
import {
  freePort,
  holdAllPorts,
  holdPort,
  homeWithPeerPorts,
  OTHER_MACHINE,
  refused,
  SOMEONE_ELSE,
  savedState,
  statusJson,
  THIS_MACHINE,
  twoMachines,
} from "./two-machines";

useNodes();

test("a start of a name live on another machine is refused with that machine and the project's folder there @devsite-node", async () => {
  const { here, there } = await twoMachines();
  const dev = await startDevServer();
  await register(there, "web", {
    port: dev.port,
    folder: join(there.home, "Projects", "acme-web"),
  });
  const res = await register(here, "web", { port: dev.port });
  expect(res.status).toBe(409);
  expect(await res.json()).toEqual({
    error: "web.internal runs on Mac mini from ~/Projects/acme-web",
  });
  expect((await status(here)).projects.web).toBeUndefined();
});

test("a name the other machine only shows the offline page for starts here @devsite-node", async () => {
  const { here, there } = await twoMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  await dev.close();
  expect((await register(here, "web", { port: 1 })).status).toBe(200);
});

test("a machine that gives no answer does not block a start @devsite-node", async () => {
  const peerPort = await freePort();
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: { status: statusJson(THIS_MACHINE, [OTHER_MACHINE]) },
  });
  expect((await register(here, "web", { port: 1 })).status).toBe(200);
});

test("a node refuses a call from a device of another Tailscale user, so its live name does not block that start @devsite-node", async () => {
  const { here, there, peerPort } = await twoMachines({ otherSeesCaller: SOMEONE_ELSE });
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await register(here, "web", { port: 1 })).status).toBe(200);
  const direct = await fetch(`http://[::1]:${peerPort}/projects/web`, {
    headers: { "devsite-protocol": "1" },
  });
  expect(direct.status).toBe(403);
});

test("the node's address on the tailnet serves no dev server: other devices reach them through Caddy @devsite-node", async () => {
  const { there, peerPort } = await twoMachines();
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const res = await fetch(`http://[::1]:${peerPort}/`, {
    headers: { host: "web.internal", "devsite-protocol": "1" },
  });
  expect(res.status).toBe(404);
  expect(await res.text()).not.toContain("web /");
});

// The other machine at ::1, with `serve` on the shared peer port (or nothing there), as this machine's node lists it.
async function listedAs(serve?: (server: ReturnType<typeof createServer>) => void) {
  const peerPort = await freePort();
  const other = createServer();
  serve?.(other);
  if (serve !== undefined) await new Promise<void>((r) => other.listen(peerPort, "::1", r));
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: { status: statusJson(THIS_MACHINE, [OTHER_MACHINE]) },
  });
  const list = await (await fetch(`${here.url}/peers`)).json();
  other.closeAllConnections();
  other.close();
  return { list, peerPort };
}

test("a machine whose node speaks another protocol is listed with that protocol @devsite-node", async () => {
  const { list, peerPort } = await listedAs((s) =>
    s.on("request", (_req, res) => {
      res.writeHead(400, { "devsite-protocol": "2" });
      res.end();
    }),
  );
  expect(list).toEqual([
    { machine: "Mac mini", ip: "::1", state: "other-protocol", protocol: 2, port: peerPort },
  ]);
});

test("a machine with nothing on the peer port is listed as refused: no devsite, or its node stopped @devsite-node", async () => {
  const { list, peerPort } = await listedAs();
  expect(list).toEqual([{ machine: "Mac mini", ip: "::1", state: "refused", port: peerPort }]);
});

test("a machine that never replies is listed as timeout: it sleeps, is off, or drops the call @devsite-node", async () => {
  // Accepts the connection and sends nothing, as a dropped packet gives no reply.
  const { list, peerPort } = await listedAs((s) => s.on("request", () => {}));
  expect(list).toEqual([{ machine: "Mac mini", ip: "::1", state: "timeout", port: peerPort }]);
});

test("a machine where another program holds the peer port is listed as not-a-node @devsite-node", async () => {
  const { list, peerPort } = await listedAs((s) =>
    s.on("request", (_req, res) => {
      res.end("hello");
    }),
  );
  expect(list).toEqual([{ machine: "Mac mini", ip: "::1", state: "not-a-node", port: peerPort }]);
});

// DEVSITE_TAILNET_REFRESH_MS is short in tests, so the next refresh comes within a few polls.
async function eventually(check: () => Promise<boolean>) {
  const deadline = Date.now() + 3000;
  while (!(await check()) && Date.now() < deadline) await new Promise((r) => setTimeout(r, 50));
}

test("a peer port taken on this machine shows in the node's status with the fallback port it listens on, and the node moves back once the port is free @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdPort(peerPort, "::1");
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: { status: statusJson(OTHER_MACHINE, []) },
  });
  const listeners = async () =>
    ((await (await fetch(`${here.url}/status`)).json()) as { tailnetListeners: unknown })
      .tailnetListeners;
  expect(await listeners()).toEqual([
    { address: `[::1]:${peerPort}`, error: "EADDRINUSE", fallback: `[::1]:${peerPort + 1}` },
  ]);
  const hello = await fetch(`http://[::1]:${peerPort + 1}/hello`, {
    headers: { "devsite-protocol": "1" },
  });
  expect(hello.headers.get("devsite-protocol")).toBe("1");
  await release();
  await eventually(async () => !JSON.stringify(await listeners()).includes("EADDRINUSE"));
  expect(await listeners()).toEqual([{ address: `[::1]:${peerPort}` }]);
  expect(await refused(peerPort + 1, "::1")).toBe(true);
});

test("a fallback port another program also holds is skipped for the next one @devsite-node", async () => {
  const peerPort = await freePort();
  const releases = [await holdPort(peerPort, "::1"), await holdPort(peerPort + 1, "::1")];
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: { status: statusJson(OTHER_MACHINE, []) },
  });
  const status = (await (await fetch(`${here.url}/status`)).json()) as {
    tailnetListeners: unknown;
  };
  for (const release of releases) await release();
  expect(status.tailnetListeners).toEqual([
    { address: `[::1]:${peerPort}`, error: "EADDRINUSE", fallback: `[::1]:${peerPort + 2}` },
  ]);
});

test("with the peer port taken on the other machine's Tailscale IP, a start of a name live there is still refused @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdPort(peerPort, OTHER_MACHINE.ip);
  const { here, there } = await twoMachines({ peerPort });
  const dev = await startDevServer();
  await register(there, "web", {
    port: dev.port,
    folder: join(there.home, "Projects", "acme-web"),
  });
  // The other node moves back to the peer port at the tailnet refresh after the release, so the release waits for the last call.
  try {
    const res = await register(here, "web", { port: dev.port });
    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({
      error: "web.internal runs on Mac mini from ~/Projects/acme-web",
    });
    expect(await (await fetch(`${here.url}/peers`)).json()).toEqual([
      { machine: "Mac mini", ip: "::1", state: "same-protocol", port: peerPort + 1 },
    ]);
  } finally {
    await release();
  }
});

test("with a program on the other machine's peer port that speaks no HTTP, a start of a name live there is still refused @devsite-node", async () => {
  const peerPort = await freePort();
  const holder = createNetServer((s) => s.end("SSH-2.0-OpenSSH\r\n"));
  await new Promise<void>((r) => holder.listen(peerPort, OTHER_MACHINE.ip, r));
  const { here, there } = await twoMachines({ peerPort });
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const res = await register(here, "web", { port: dev.port });
  holder.close();
  expect(res.status).toBe(409);
});

test("a node that moved back to the peer port from its fallback port is found there @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdPort(peerPort, OTHER_MACHINE.ip);
  const { here, there } = await twoMachines({ peerPort });
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await register(here, "web", { port: dev.port })).status).toBe(409);
  await release();
  await eventually(() => refused(peerPort + 1, OTHER_MACHINE.ip));
  expect(await refused(peerPort + 1, OTHER_MACHINE.ip)).toBe(true);
  expect((await register(here, "web", { port: dev.port })).status).toBe(409);
});

test("a node on another protocol does not block a start @devsite-node", async () => {
  const peerPort = await freePort();
  const older = createServer((_req, res) => {
    res.writeHead(400, { "devsite-protocol": "0" });
    res.end();
  });
  await new Promise<void>((r) => older.listen(peerPort, "::1", r));
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: { status: statusJson(THIS_MACHINE, [OTHER_MACHINE]) },
  });
  const res = await register(here, "web", { port: 1 });
  older.close();
  expect(res.status).toBe(200);
});

test("only machines of this Tailscale user are asked: a phone and another user's machine are skipped @devsite-node", async () => {
  const peerPort = await freePort();
  const here = await startTestNode(undefined, {
    peerPort,
    tailnet: {
      status: statusJson(THIS_MACHINE, [
        { ...OTHER_MACHINE, os: "iOS" },
        { ip: "127.0.0.2", name: "Shared machine", user: SOMEONE_ELSE },
      ]),
    },
  });
  expect(await (await fetch(`${here.url}/peers`)).json()).toEqual([]);
});

test("a node takes its first request only once it has read the tailnet, so it knows the other machines @devsite-node", async () => {
  const answers = mkdtempSync(join(tmpdir(), "devsite-tailnet-"));
  writeFileSync(join(answers, "status.json"), JSON.stringify(statusJson(THIS_MACHINE, [])));
  writeFileSync(join(answers, "delay"), "1");
  const port = await freePort();
  const [program, args] = nodeCommand(String(port));
  const child = spawn(program, args, {
    env: {
      ...process.env,
      DEVSITE_USER_HOME: mkdtempSync(join(tmpdir(), "devsite-home-")),
      DEVSITE_FAKE_TAILSCALE: answers,
      DEVSITE_PEER_PORT: String(await freePort()),
    },
    stdio: "ignore",
  });
  try {
    let first: { tailnetListeners?: unknown[] } | null = null;
    for (let i = 0; i < 400 && first === null; i++) {
      first = await fetch(`http://127.0.0.1:${port}/status`).then(
        (r) => r.json() as Promise<{ tailnetListeners?: unknown[] }>,
        () => null,
      );
      if (first === null) await Bun.sleep(10);
    }
    expect(first?.tailnetListeners).toHaveLength(1);
  } finally {
    child.kill();
  }
});

// --- a node with no free port of the peer port and its fallback ports (#127) ---

test("with the peer port and every fallback port taken on the other machine's Tailscale IP, a start of a name live there is still refused @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdAllPorts(peerPort, OTHER_MACHINE.ip);
  const { here, there } = await twoMachines({ peerPort });
  const dev = await startDevServer();
  await register(there, "web", {
    port: dev.port,
    folder: join(there.home, "Projects", "acme-web"),
  });
  const res = await register(here, "web", { port: dev.port });
  const peers = await (await fetch(`${here.url}/peers`)).json();
  await release();
  expect(res.status).toBe(409);
  expect(await res.json()).toEqual({
    error: "web.internal runs on Mac mini from ~/Projects/acme-web",
  });
  const given = savedState(there.home).fallbackPort;
  expect(given).toBeNumber();
  expect([peerPort, ...fallbackPorts(peerPort)]).not.toContain(given as number);
  expect(savedState(here.home).peerPorts).toEqual({ [OTHER_MACHINE.ip]: given as number });
  expect(peers).toEqual([{ machine: "Mac mini", ip: "::1", state: "same-protocol", port: given }]);
});

test("a node listens on the port the OS gave it again after a restart @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdAllPorts(peerPort, "::1");
  const options = { peerPort, tailnet: { status: statusJson(OTHER_MACHINE, []) } };
  const fallbackOf = async (node: { url: string }) => {
    const s = (await (await fetch(`${node.url}/status`)).json()) as {
      tailnetListeners: { fallback?: string }[];
    };
    return s.tailnetListeners[0]?.fallback;
  };
  const first = await startTestNode(undefined, options);
  const given = savedState(first.home).fallbackPort;
  expect(await fallbackOf(first)).toBe(`[::1]:${given}`);
  await first.stop();
  const again = await startTestNode(first.home, options);
  const after = await fallbackOf(again);
  await release();
  expect(after).toBe(`[::1]:${given}`);
});

test("a port told by a device of another Tailscale user is not saved @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdAllPorts(peerPort, THIS_MACHINE.ip);
  const { here, there } = await twoMachines({ peerPort, otherSeesCaller: SOMEONE_ELSE });
  await release();
  expect(savedState(here.home).fallbackPort).toBeNumber();
  expect(savedState(there.home).peerPorts ?? {}).toEqual({});
});

test("a saved port that nothing listens on is deleted, and the call goes to the peer port @devsite-node", async () => {
  const peerPort = await freePort();
  const stale = await freePort();
  const { here, there } = await twoMachines({
    peerPort,
    hereHome: homeWithPeerPorts({ [OTHER_MACHINE.ip]: stale }),
  });
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await register(here, "web", { port: dev.port })).status).toBe(409);
  expect(savedState(here.home).peerPorts).toEqual({});
});

test("a saved port where another program answers is deleted, and the call goes to the peer port @devsite-node", async () => {
  const peerPort = await freePort();
  const taken = await freePort();
  const release = await holdPort(taken, OTHER_MACHINE.ip);
  const { here, there } = await twoMachines({
    peerPort,
    hereHome: homeWithPeerPorts({ [OTHER_MACHINE.ip]: taken }),
  });
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  const res = await register(here, "web", { port: dev.port });
  await release();
  expect(res.status).toBe(409);
  expect(savedState(here.home).peerPorts).toEqual({});
});

// A port that accepts each call and never answers, as a machine that drops it: a call there alone would never clear the saved port.
test("a node that starts on the peer port tells the other machines, so a saved port of an earlier run is deleted @devsite-node", async () => {
  const peerPort = await freePort();
  const silent = await freePort();
  const holder = createNetServer(() => {});
  await new Promise<void>((r) => holder.listen(silent, OTHER_MACHINE.ip, r));
  const { here } = await twoMachines({
    peerPort,
    hereHome: homeWithPeerPorts({ [OTHER_MACHINE.ip]: silent }),
  });
  await eventually(async () => Object.keys(savedState(here.home).peerPorts ?? {}).length === 0);
  holder.close();
  expect(savedState(here.home).peerPorts).toEqual({});
});

test("a node that gets the peer port back closes the port the OS gave and tells the other machines @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdAllPorts(peerPort, OTHER_MACHINE.ip);
  const { here, there } = await twoMachines({ peerPort });
  const given = savedState(there.home).fallbackPort as number;
  expect(savedState(here.home).peerPorts).toEqual({ [OTHER_MACHINE.ip]: given });
  await release();
  await eventually(async () => Object.keys(savedState(here.home).peerPorts ?? {}).length === 0);
  expect(savedState(here.home).peerPorts).toEqual({});
  expect(await refused(given, OTHER_MACHINE.ip)).toBe(true);
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await register(here, "web", { port: dev.port })).status).toBe(409);
});

// --- a port carried by hand between two machines whose ports are all taken (#171) ---

const savePeerPort = (node: { url: string }, machine: string, port: unknown) =>
  fetch(`${node.url}/peer-ports`, { method: "POST", body: JSON.stringify({ machine, port }) });

test("with every port taken on both machines, a port saved by hand on each machine lets a start of a name live on the other be refused @devsite-node", async () => {
  const peerPort = await freePort();
  const releaseHere = await holdAllPorts(peerPort, THIS_MACHINE.ip);
  const releaseThere = await holdAllPorts(peerPort, OTHER_MACHINE.ip);
  const { here, there } = await twoMachines({ peerPort });
  const hereGiven = savedState(here.home).fallbackPort as number;
  const thereGiven = savedState(there.home).fallbackPort as number;
  expect((await savePeerPort(here, OTHER_MACHINE.name, thereGiven)).status).toBe(200);
  expect((await savePeerPort(there, THIS_MACHINE.name, hereGiven)).status).toBe(200);
  const dev = await startDevServer();
  await register(there, "web", {
    port: dev.port,
    folder: join(there.home, "Projects", "acme-web"),
  });
  const res = await register(here, "web", { port: dev.port });
  await Promise.all([releaseHere(), releaseThere()]);
  expect(res.status).toBe(409);
  expect(await res.json()).toEqual({
    error: "web.internal runs on Mac mini from ~/Projects/acme-web",
  });
  expect(savedState(here.home).peerPorts).toEqual({ [OTHER_MACHINE.ip]: thereGiven });
});

test("a port saved by hand that nothing listens on is deleted, and the call goes to the peer port @devsite-node", async () => {
  const { here, there, peerPort } = await twoMachines();
  const stale = await freePort();
  expect(stale).not.toBe(peerPort);
  expect((await savePeerPort(here, OTHER_MACHINE.name, stale)).status).toBe(200);
  const dev = await startDevServer();
  await register(there, "web", { port: dev.port });
  expect((await register(here, "web", { port: dev.port })).status).toBe(409);
  expect(savedState(here.home).peerPorts).toEqual({});
});

test("a port saved by hand for a machine Tailscale does not list as a machine of this user is refused, naming the machine @devsite-node", async () => {
  const { here } = await twoMachines();
  const res = await savePeerPort(here, "Mac Studio", 52011);
  expect(res.status).toBe(400);
  expect(await res.json()).toEqual({
    error: "Tailscale lists no machine of your user named Mac Studio",
  });
  expect(savedState(here.home).peerPorts ?? {}).toEqual({});
});

test("a port saved by hand that is no port is refused, naming the value @devsite-node", async () => {
  const { here } = await twoMachines();
  const res = await savePeerPort(here, OTHER_MACHINE.name, 70000);
  expect(res.status).toBe(400);
  expect(await res.json()).toEqual({ error: "70000 is not a port (1-65535)" });
});
