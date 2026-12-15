// What the takeover tests (#110) share: two real nodes on loopback (tests/two-machines.ts), a local fake of Tailscale's OAuth token and split DNS API, stand-ins for one of the two nodes, and a shorter heartbeat interval. This machine (MacBook Pro, 127.0.0.1) sorts after the other machine (Mac mini, ::1).
import { afterEach } from "bun:test";
import { appendFileSync, existsSync, mkdtempSync, writeFileSync } from "node:fs";
import { createServer, get, type IncomingMessage, type ServerResponse } from "node:http";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { RouteState } from "../src/node-api";
import { startTestNode } from "./node-helpers";
import { serving } from "./serving";
import { fakeSplitDnsApi, type Route, SECRET } from "./split-dns-api";
import { freePort, ME, OTHER_MACHINE, statusJson, THIS_MACHINE, twoMachines } from "./two-machines";

export const HEARTBEAT_MS = 400;

export function keychain(secret: string | null) {
  const dir = mkdtempSync(join(tmpdir(), "devsite-keychain-"));
  if (secret !== null) writeFileSync(join(dir, "secret"), secret);
  return dir;
}

export async function startMachines(
  route: Route,
  secrets: { here?: string | null; there?: string | null } = {},
  // thereServes: what the other machine can serve, everything when left out. peerPort: a port the test set up first. up: each machine's `tailscale ping` of the other gets a pong. beforeThere: what the test waits for, with this fake API, before the other machine's node starts.
  {
    hereEnv = {},
    thereEnv = {},
    thereServes = {},
    peerPort,
    up,
    beforeThere,
  }: {
    hereEnv?: Record<string, string>;
    thereEnv?: Record<string, string>;
    thereServes?: Parameters<typeof serving>[1];
    peerPort?: number;
    up?: boolean;
    beforeThere?: (api: ReturnType<typeof fakeSplitDnsApi>) => Promise<unknown>;
  } = {},
) {
  const api = fakeSplitDnsApi(route);
  const env = (secret: string | null) => ({
    DEVSITE_TAILSCALE_API: api.url,
    DEVSITE_HEARTBEAT_MS: String(HEARTBEAT_MS),
    DEVSITE_FAKE_SECURITY: keychain(secret),
  });
  const machines = await twoMachines({
    peerPort,
    hereEnv: {
      ...env(secrets.here === undefined ? SECRET : secrets.here),
      ...(await serving(THIS_MACHINE.ip)),
      ...hereEnv,
    },
    thereEnv: {
      ...env(secrets.there === undefined ? SECRET : secrets.there),
      ...(await serving(OTHER_MACHINE.ip, thereServes)),
      ...thereEnv,
    },
    up,
    beforeThere: beforeThere && (() => beforeThere(api)),
  });
  return { ...machines, api };
}

// The node's stand-in sleep listener reads its events from the folder; released: the node let the sleep go on.
export function sleepEvents() {
  const dir = mkdtempSync(join(tmpdir(), "devsite-sleep-"));
  return {
    env: { DEVSITE_FAKE_SLEEP: dir },
    send: (event: "sleep" | "wake") => appendFileSync(join(dir, "events"), `${event}\n`),
    released: () => existsSync(join(dir, "released")),
  };
}

export async function until(check: () => boolean | Promise<boolean>, ms: number): Promise<number> {
  const start = Date.now();
  while (!(await check())) {
    if (Date.now() - start > ms) throw new Error(`not within ${ms} ms`);
    await Bun.sleep(20);
  }
  return Date.now() - start;
}

export const routeOf = async (node: { url: string }) =>
  ((await (await fetch(`${node.url}/status`)).json()) as { route: RouteState }).route;

export const routeIs = (api: { state: { route: Route } }, ip: string) => () =>
  api.state.route?.join() === ip;

const stops: (() => void)[] = [];
// A suite that calls nodeBesideMain calls this once at its top, so the stand-in stops after each test.
export function useStandIns() {
  afterEach(() => {
    for (const stop of stops.splice(0)) stop();
  });
}

// A stand-in for the main machine's node, whose open connection the test cuts, and a real node that follows it, with env added to its own.
export async function nodeBesideMain(env: Record<string, string> = {}) {
  const api = fakeSplitDnsApi([THIS_MACHINE.ip]);
  const peerPort = await freePort();
  const open = new Set<ServerResponse>();
  let opened = 0;
  let closedAt = 0;
  const answer = (req: IncomingMessage, res: ServerResponse) => {
    res.writeHead(200, { "devsite-protocol": "1" });
    // The node tells its port at its start (#127); that call is no connection for heartbeats.
    if (req.method === "POST" && req.url === "/port") return res.end("{}");
    res.write("heartbeat\n");
    opened += 1;
    open.add(res);
    res.on("close", () => {
      open.delete(res);
      closedAt = Date.now();
    });
  };
  const listen = async () => {
    const s = createServer(answer);
    await new Promise<void>((r) => s.listen(peerPort, THIS_MACHINE.ip, r));
    return s;
  };
  let main = await listen();
  const heartbeats = setInterval(() => {
    for (const res of open) res.write("heartbeat\n");
  }, HEARTBEAT_MS);
  const cut = () => {
    main.closeAllConnections();
    main.close();
  };
  stops.push(() => {
    clearInterval(heartbeats);
    cut();
  });
  const node = await startTestNode(undefined, {
    peerPort,
    env: {
      DEVSITE_TAILSCALE_API: api.url,
      DEVSITE_HEARTBEAT_MS: String(HEARTBEAT_MS),
      DEVSITE_FAKE_SECURITY: keychain(SECRET),
      ...(await serving(OTHER_MACHINE.ip)),
      ...env,
    },
    tailnet: { status: statusJson(OTHER_MACHINE, [THIS_MACHINE]) },
  });
  await until(() => opened === 1, 5000);
  return {
    api,
    node,
    cut,
    // The newest heartbeat, sent as a whole before the test goes on.
    heartbeat: async () => {
      const at = Date.now();
      for (const res of open) res.write("heartbeat\n");
      await Bun.sleep(50);
      return at;
    },
    going: () => {
      for (const res of open) res.end("going\n");
    },
    opened: () => opened,
    // When a connection for heartbeats last closed.
    closedAt: () => closedAt,
    back: async () => {
      main = await listen();
    },
  };
}

// The main machine's node alone, and what it answers another node.
export async function mainAlone(env: Record<string, string>) {
  const api = fakeSplitDnsApi([THIS_MACHINE.ip]);
  const peerPort = await freePort();
  const here = await startTestNode(undefined, {
    peerPort,
    env: {
      DEVSITE_TAILSCALE_API: api.url,
      DEVSITE_FAKE_SECURITY: keychain(SECRET),
      ...(await serving(THIS_MACHINE.ip)),
      ...env,
    },
    tailnet: {
      status: statusJson(THIS_MACHINE, [OTHER_MACHINE]),
      whois: { [THIS_MACHINE.ip]: { UserProfile: { ID: ME } } },
    },
  });
  while ((await routeOf(here)).role !== "main") await Bun.sleep(20);
  const ask = (path: string) =>
    new Promise<IncomingMessage>((resolve, reject) => {
      get(
        { host: THIS_MACHINE.ip, port: peerPort, path, headers: { "devsite-protocol": "1" } },
        resolve,
      ).on("error", reject);
    });
  return { api, here, ask };
}
