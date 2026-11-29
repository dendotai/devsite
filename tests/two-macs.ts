// Nodes on two Macs of one tailnet (#66), as two real nodes on loopback: this Mac's Tailscale IP is 127.0.0.1 and the other Mac's is ::1, both on one peer port, as every Mac uses one fixed port. The fake tailscale gives each node its own `status --json` and `whois --json` answers.
import { createServer } from "node:http";
import { createServer as createNetServer } from "node:net";
import { fallbackPorts } from "../src/node/tailnet";
import { startTestNode } from "./node-helpers";

export const ME = 1001;
export const SOMEONE_ELSE = 2002;
export const THIS_MAC = { ip: "127.0.0.1", name: "MacBook Pro" };
export const OTHER_MAC = { ip: "::1", name: "Mac mini" };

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

// A port free on both loopback addresses, for a port every Mac shares, with its fallback ports free too. It lies below the ephemeral range of macOS (49152 up) and of Linux (32768 up), as the node's peer port (NODE_PORT) does: the OS gives a port 0 server or an outgoing connection a port from that range, so a port there can be taken between this check and the listen.
export async function freePort(): Promise<number> {
  for (;;) {
    const port = 20_000 + Math.floor(Math.random() * 12_000);
    const ports = [port, ...fallbackPorts(port)];
    const free = await Promise.all(
      ports.flatMap((p) => [isFree(p, "127.0.0.1"), isFree(p, "::1")]),
    );
    if (free.every(Boolean)) return port;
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

// Whether nothing listens on the port at ip.
export const refused = (port: number, ip: string) =>
  fetch(`http://${ip.includes(":") ? `[${ip}]` : ip}:${port}/hello`).then(
    () => false,
    () => true,
  );

// This Mac's node and the other Mac's node, each of user ME, each seeing the other as a peer. On loopback a call comes from the address it goes to, so each node's whois answer is keyed by its own address. otherSeesCaller: the user the other Mac's whois names for every caller. hereEnv, thereEnv: what each node's process gets on top. peerPort: a port the test set up first. up: each node's `tailscale ping` of the other gets a pong, as between two Macs that are up.
export async function twoMacs(
  opts: {
    otherSeesCaller?: number;
    hereEnv?: Record<string, string>;
    thereEnv?: Record<string, string>;
    peerPort?: number;
    up?: boolean;
  } = {},
) {
  const peerPort = opts.peerPort ?? (await freePort());
  const here = await startTestNode(undefined, {
    peerPort,
    env: opts.hereEnv,
    tailnet: {
      status: statusJson(THIS_MAC, [OTHER_MAC]),
      whois: { [THIS_MAC.ip]: whois(ME, OTHER_MAC) },
      pongs: opts.up ? [OTHER_MAC.ip] : [],
    },
  });
  const there = await startTestNode(undefined, {
    peerPort,
    env: opts.thereEnv,
    tailnet: {
      status: statusJson(OTHER_MAC, [THIS_MAC]),
      whois: { [OTHER_MAC.ip]: whois(opts.otherSeesCaller ?? ME, THIS_MAC) },
      pongs: opts.up ? [THIS_MAC.ip] : [],
    },
  });
  return { here, there, peerPort };
}
