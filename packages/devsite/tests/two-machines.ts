// Nodes on two machines of one tailnet (#66), as two real nodes on loopback: this machine's Tailscale IP is 127.0.0.1 and the other machine's is ::1, both on one peer port, as every machine uses one fixed port. The fake tailscale gives each node its own `status --json` and `whois --json` answers.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { connect, createServer as createNetServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fallbackPorts, startTestNode } from "./node-helpers";

export const ME = 1001;
export const SOMEONE_ELSE = 2002;
export const THIS_MACHINE = { ip: "127.0.0.1", name: "MacBook Pro" };
export const OTHER_MACHINE = { ip: "::1", name: "Mac mini" };

type Device = { ip: string; name: string };

export function statusJson(self: Device, peers: Array<Device & { os?: string; user?: number }>) {
  return {
    BackendState: "Running",
    Self: { HostName: self.name, OS: "macOS", UserID: ME, TailscaleIPs: [self.ip] },
    Peer: Object.fromEntries(
      peers.map((p, i) => [
        `nodekey:${i}`,
        {
          HostName: p.name,
          OS: p.os ?? "macOS",
          UserID: p.user ?? ME,
          TailscaleIPs: [p.ip],
          Online: true,
        },
      ]),
    ),
  };
}

// caller: the device a call comes from, as Tailscale names its addresses.
const whois = (user: number, caller: Device) => ({
  Node: { User: user, Addresses: [`${caller.ip}/${caller.ip.includes(":") ? 128 : 32}`] },
  UserProfile: { ID: user },
});

const isFree = (port: number, host: string) =>
  new Promise<boolean>((resolve) => {
    const s = createServer();
    s.once("error", () => resolve(false));
    s.listen(port, host, () => s.close(() => resolve(true)));
  });

// Under `bun test --parallel`, each worker (BUN_TEST_WORKER_ID, from 1) picks from its own slice of the range, so two workers never pick one port between the check and the listen. A machine with more than 16 workers shares slices.
const RANGE_START = 20_000;
const RANGE_SIZE = 12_000;
const WORKER_SLICES = 16;
const workerId = Number(process.env.BUN_TEST_WORKER_ID) || 0;
const [sliceStart, sliceSize] =
  workerId === 0
    ? [RANGE_START, RANGE_SIZE]
    : [
        RANGE_START + ((workerId - 1) % WORKER_SLICES) * (RANGE_SIZE / WORKER_SLICES),
        RANGE_SIZE / WORKER_SLICES,
      ];

// A test picks its ports before anything listens on them (the relay tests pick the other machine's Caddy port before the nodes start), so a port given out still looks free: the recent picks stay out of the next ones.
const RECENT_PICKS_KEPT = 32;
let recentPicks = new Set<number>();

// A port free on both loopback addresses, for a port every machine shares, with its fallback ports free too. It lies below the ephemeral range of macOS (49152 up) and of Linux (32768 up), as the node's peer port (NODE_PORT) does: the OS gives a port 0 server or an outgoing connection a port from that range, so a port there can be taken between this check and the listen.
export async function freePort(): Promise<number> {
  for (;;) {
    const port = sliceStart + Math.floor(Math.random() * (sliceSize - fallbackPorts(0).length));
    const ports = [port, ...fallbackPorts(port)];
    if (ports.some((p) => recentPicks.has(p))) continue;
    const free = await Promise.all(
      ports.flatMap((p) => [isFree(p, "127.0.0.1"), isFree(p, "::1")]),
    );
    if (free.every(Boolean)) {
      recentPicks = new Set([...recentPicks, ...ports].slice(-RECENT_PICKS_KEPT * ports.length));
      return port;
    }
  }
}

// Another program on a port at ip, which answers as no node does. Resolves to the call that stops it.
export async function holdPort(port: number, ip: string) {
  const holder = createServer((_req, res) => res.end("hello"));
  await new Promise<void>((r) => holder.listen(port, ip, r));
  return () =>
    new Promise((r) => {
      holder.closeAllConnections();
      holder.close(r);
    });
}

// Other programs on a port and every fallback port of it at ip, so the node there gets a port from the OS. Resolves to the call that stops them.
export async function holdAllPorts(port: number, ip: string) {
  const releases = await Promise.all([port, ...fallbackPorts(port)].map((p) => holdPort(p, ip)));
  return () => Promise.all(releases.map((release) => release()));
}

const stateFile = (home: string) =>
  join(home, "Library", "Application Support", "devsite", "state.json");

// The state file of the node with this home; empty before the node writes one.
export function savedState(home: string): {
  fallbackPort?: number;
  peerPorts?: Record<string, number>;
} {
  const file = stateFile(home);
  return existsSync(file) ? JSON.parse(readFileSync(file, "utf8")) : {};
}

// A home whose state file holds the ports other machines' nodes told, as an earlier node left them.
export function homeWithPeerPorts(peerPorts: Record<string, number>): string {
  const home = mkdtempSync(join(tmpdir(), "devsite-home-"));
  const file = stateFile(home);
  mkdirSync(dirname(file), { recursive: true });
  writeFileSync(file, JSON.stringify({ projects: {}, peerPorts }));
  return home;
}

// A firewall at a port and its fallback ports at ip, as the macOS firewall blocks a program: it accepts each connection and closes it with no answer. Resolves to the call that stops it.
export async function blockPorts(port: number, ip: string) {
  const servers = [port, ...fallbackPorts(port)].map(() =>
    createNetServer((socket) => socket.destroy()),
  );
  await Promise.all(
    servers.map(
      (s, i) => new Promise<void>((r) => s.listen([port, ...fallbackPorts(port)][i], ip, r)),
    ),
  );
  return () => Promise.all(servers.map((s) => new Promise((r) => s.close(r))));
}

// Whether nothing listens on the port at ip. A TCP connect, as a fetch can reuse a connection the server kept after it stopped listening (#162).
export const refused = (port: number, ip: string) =>
  new Promise<boolean>((resolve) => {
    const socket = connect(port, ip);
    socket.once("connect", () => {
      socket.destroy();
      resolve(false);
    });
    socket.once("error", () => resolve(true));
  });

// This machine's node and the other machine's node, each of user ME, each seeing the other as a peer. On loopback a call comes from the address it goes to, so each node's whois answer is keyed by its own address. otherSeesCaller: the user the other machine's whois names for every caller. hereEnv, thereEnv: what each node's process gets on top. hereHome: this machine's node's home, for a state file the test wrote. peerPort: a port the test set up first. up: each node's `tailscale ping` of the other gets a pong, as between two machines that are up. beforeThere: what the test waits for before the other machine's node starts, for a machine that starts later.
export async function twoMachines(
  opts: {
    otherSeesCaller?: number;
    hereEnv?: Record<string, string>;
    thereEnv?: Record<string, string>;
    peerPort?: number;
    up?: boolean;
    hereHome?: string;
    beforeThere?: () => Promise<unknown>;
  } = {},
) {
  const peerPort = opts.peerPort ?? (await freePort());
  const here = await startTestNode(opts.hereHome, {
    peerPort,
    env: opts.hereEnv,
    tailnet: {
      status: statusJson(THIS_MACHINE, [OTHER_MACHINE]),
      whois: { [THIS_MACHINE.ip]: whois(ME, OTHER_MACHINE) },
      pongs: opts.up ? [OTHER_MACHINE.ip] : [],
    },
  });
  await opts.beforeThere?.();
  const there = await startTestNode(undefined, {
    peerPort,
    env: opts.thereEnv,
    tailnet: {
      status: statusJson(OTHER_MACHINE, [THIS_MACHINE]),
      whois: { [OTHER_MACHINE.ip]: whois(opts.otherSeesCaller ?? ME, THIS_MACHINE) },
      pongs: opts.up ? [THIS_MACHINE.ip] : [],
    },
  });
  return { here, there, peerPort };
}
