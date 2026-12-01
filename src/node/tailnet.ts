// The node's part of the tailnet (#66): the other Macs' nodes it asks, and the check it makes on each call it answers.
import { execFile } from "node:child_process";
import { connect } from "node:net";
import { IPV4, TAILSCALE_APP_CLI } from "../tailscale";

// Each call between nodes carries this number, and each answer carries the answering node's; a node on another number shows in `doctor`.
export const PROTOCOL = 1;
export const PROTOCOL_HEADER = "devsite-protocol";

// A Mac that is asleep or off drops the packets, so the call waits this long for no answer.
const PEER_MS = 1500;
const TAILSCALE_MS = 3000;

export type Peer = { mac: string; ip: string };
// name: this Mac's Tailscale device name. macs: every other Mac of this user; peers: those Tailscale lists as online.
export type Tailnet = { ips: string[]; name: string; user: number; macs: Peer[]; peers: Peer[] };

// DEVSITE_TAILSCALE names the CLI the node runs, for a stand-in in tests. The Mac App Store and standalone Tailscale apps put no `tailscale` on PATH; their CLI sits inside the app.
// That CLI, run with no terminal as launchd runs the node, starts the Tailscale GUI and prints no answer; TAILSCALE_BE_CLI=1 makes it act as the CLI.
function tailscale(args: string[], env: TailnetEnv): Promise<string | null> {
  const run = (cmd: string) =>
    new Promise<{ out: string | null; missing: boolean }>((resolve) => {
      const cliEnv = { ...process.env, TAILSCALE_BE_CLI: "1" };
      execFile(cmd, args, { timeout: TAILSCALE_MS, env: cliEnv }, (err, stdout) => {
        resolve({
          out: err ? null : stdout,
          missing: (err as { code?: unknown })?.code === "ENOENT",
        });
      });
    });
  if (env.DEVSITE_TAILSCALE) return run(env.DEVSITE_TAILSCALE).then((r) => r.out);
  return run("tailscale").then((r) =>
    r.missing ? run(TAILSCALE_APP_CLI).then((a) => a.out) : r.out,
  );
}

export type TailnetEnv = { DEVSITE_TAILSCALE?: string };

type Device = {
  HostName?: unknown;
  OS?: unknown;
  UserID?: unknown;
  TailscaleIPs?: unknown;
  Online?: unknown;
};

// The one Tailscale IP of a Mac that other nodes call and key it by.
export const peerIpOf = (ips: string[]) => ips.find((a) => IPV4.test(a)) ?? ips[0];

const ipsOf = (d: Device) =>
  Array.isArray(d.TailscaleIPs)
    ? d.TailscaleIPs.filter((a): a is string => typeof a === "string")
    : [];

// This Mac's Tailscale IPs and user, and the other Macs of the same user: a phone runs no node. A request asks only those Tailscale lists as online, which spares a wait on a Mac that sleeps; the takeover vote asks every Mac. null when Tailscale is not running.
export async function readTailnet(env: TailnetEnv): Promise<Tailnet | null> {
  const out = await tailscale(["status", "--json"], env);
  if (out === null) return null;
  let s: { BackendState?: unknown; Self?: Device; Peer?: Record<string, Device> };
  try {
    s = JSON.parse(out);
  } catch {
    return null;
  }
  const user = s.Self?.UserID;
  if (s.BackendState !== "Running" || s.Self === undefined || typeof user !== "number") return null;
  const peerOf = (d: Device): Peer[] => {
    if (d.OS !== "macOS" || d.UserID !== user) return [];
    const ip = peerIpOf(ipsOf(d));
    return ip !== undefined && typeof d.HostName === "string" ? [{ mac: d.HostName, ip }] : [];
  };
  const devices = Object.values(s.Peer ?? {});
  const macs = devices.flatMap(peerOf);
  const peers = devices.filter((d) => d.Online !== false).flatMap(peerOf);
  const name = typeof s.Self.HostName === "string" ? s.Self.HostName : "";
  return { ips: ipsOf(s.Self), name, user, macs, peers };
}

// Whether the device at a Tailscale IP is up: `tailscale ping` sends a disco ping, which passes through neither device's firewall nor Tailscale's access rules, so a device whose node no call reaches still answers (#126). A Mac that sleeps or is off gives no pong.
async function pongs(ip: string, env: TailnetEnv): Promise<boolean> {
  const out = await tailscale(["ping", "--c", "1", "--timeout", `${PEER_MS}ms`, ip], env);
  return out?.includes("pong") ?? false;
}

// A hung node's Mac still accepts the connection, while a Tailscale access rule drops it.
function connects(ip: string, port: number): Promise<boolean> {
  return new Promise((resolve) => {
    const socket = connect({ host: ip, port, timeout: PEER_MS });
    const done = (opened: boolean) => {
      socket.destroy();
      resolve(opened);
    };
    socket.once("connect", () => done(true));
    socket.once("timeout", () => done(false));
    socket.once("error", () => done(false));
  });
}

// Why a node gave no answer (#126). blocked: its Mac is up, but no call reaches the node (a firewall or a Tailscale access rule). hung: its Mac accepts the connection, and the node sends nothing. gone: its Mac sleeps, is off, or left the network.
export type Silence = "blocked" | "hung" | "gone";

const silenceOf = (answer: PeerAnswer, opened: boolean, up: boolean): Silence | null => {
  if (answer.state !== "timeout" && answer.state !== "not-a-node") return null;
  if (answer.state === "timeout" && opened) return "hung";
  return up ? "blocked" : "gone";
};

// A call to a peer's node, with the ping and the connection that tell why it gave no answer, at once, so a Mac that sleeps costs one wait.
export async function reachPeer(
  peer: Peer,
  path: string,
  caller: PeerCaller,
  env: TailnetEnv,
): Promise<{ answer: PeerAnswer; silence: Silence | null }> {
  const [answer, opened, up] = await Promise.all([
    caller.ask(peer, path),
    connects(peer.ip, caller.portOf(peer)),
    pongs(peer.ip, env),
  ]);
  return { answer, silence: silenceOf(answer, opened, up) };
}

// The Tailscale user who owns a tailnet IP, and every IP of that device; null for an address outside the tailnet.
export async function whois(
  ip: string,
  env: TailnetEnv,
): Promise<{ user: number; ips: string[] } | null> {
  const out = await tailscale(["whois", "--json", ip], env);
  if (out === null) return null;
  try {
    const w = JSON.parse(out) as { Node?: { Addresses?: unknown }; UserProfile?: { ID?: unknown } };
    const id = w.UserProfile?.ID;
    if (typeof id !== "number") return null;
    const addresses = Array.isArray(w.Node?.Addresses) ? w.Node.Addresses : [];
    const ips = addresses.flatMap((a) => (typeof a === "string" ? [a.replace(/\/\d+$/, "")] : []));
    return { user: id, ips };
  } catch {
    return null;
  }
}

// denied: a node on this protocol refused the call (its whois named another user). refused: the Mac is reachable and nothing listens on the port (no devsite, or its node stopped). timeout: no reply (the Mac sleeps, is off, or its firewall drops the call). not-a-node: another program on the port: an HTTP answer with no protocol header (http), one that is no HTTP, or a connection it closes.
export type PeerAnswer =
  | { state: "answer"; body: unknown }
  | { state: "other-protocol"; protocol: number | null }
  | { state: "not-a-node"; http?: true }
  | { state: "refused" | "timeout" | "denied" };

// bun puts the code on the error, Node on its cause.
const codeOf = (err: unknown) => {
  const e = err as { code?: unknown; cause?: { code?: unknown } };
  return e.code ?? e.cause?.code;
};

// The Mac is out of reach, as a Mac that sleeps or is off.
const NO_ROUTE = new Set(["EHOSTUNREACH", "ENETUNREACH", "EHOSTDOWN", "ETIMEDOUT"]);

// An IPv6 address takes brackets before its port.
export const addressOf = (ip: string, port: number) =>
  `${ip.includes(":") ? `[${ip}]` : ip}:${port}`;

export async function askPeer(
  peer: Peer,
  port: number,
  path: string,
  body?: unknown,
): Promise<PeerAnswer> {
  try {
    const res = await fetch(`http://${addressOf(peer.ip, port)}${path}`, {
      headers: { [PROTOCOL_HEADER]: String(PROTOCOL) },
      signal: AbortSignal.timeout(PEER_MS),
      ...(body === undefined ? {} : { method: "POST", body: JSON.stringify(body) }),
    });
    const theirs = res.headers.get(PROTOCOL_HEADER);
    if (theirs === null) {
      await res.body?.cancel();
      return { state: "not-a-node", http: true };
    }
    if (theirs !== String(PROTOCOL)) {
      await res.body?.cancel();
      const n = Number(theirs);
      return { state: "other-protocol", protocol: Number.isInteger(n) ? n : null };
    }
    if (!res.ok) {
      await res.body?.cancel();
      return { state: "denied" };
    }
    return { state: "answer", body: await res.json() };
  } catch (err) {
    const code = codeOf(err);
    if (code === "ECONNREFUSED") return { state: "refused" };
    const noReply = (err as Error).name === "TimeoutError" || NO_ROUTE.has(String(code));
    return noReply ? { state: "timeout" } : { state: "not-a-node" };
  }
}

// A node whose peer port another program holds on its Tailscale IP listens on the first free port of these instead, so every node can find it with no lookup service; with these taken too, on a port the OS gives, which it tells the other nodes (#127).
export const fallbackPorts = (port: number) => [1, 2, 3, 4].map((i) => port + i);

// Nothing, or another program, at the port: the Mac's node may listen on a fallback port. A timeout is not one: the Mac sleeps or drops the call, and its fallback ports would wait as long.
const nodeMayBeElsewhere = (a: PeerAnswer) => a.state === "refused" || a.state === "not-a-node";
// A node answered: on this protocol or another, or with a refusal of its own.
export const fromNode = (a: PeerAnswer) => !nodeMayBeElsewhere(a) && a.state !== "timeout";

export type PeerCaller = {
  // askPeer at the port the peer's node told, then at the peer port; after a refusal or another program's answer there, at the fallback ports, all at once.
  ask: (peer: Peer, path: string, body?: unknown) => Promise<PeerAnswer>;
  // The port the peer's node told, else the fallback port it last answered on, else the peer port.
  portOf: (peer: Peer) => number;
};

// Peer IP → the port its node told this one, and the call that keeps them after a restart.
export type PeerPorts = { ports: Record<string, number>; save: () => void };

export function makePeerCaller(peersAt: () => number, peerPorts: PeerPorts): PeerCaller {
  // Peer IP → the fallback port its node answered on.
  const found = new Map<string, number>();
  const ask = async (peer: Peer, path: string, body?: unknown): Promise<PeerAnswer> => {
    const saved = peerPorts.ports[peer.ip];
    if (saved !== undefined) {
      const a = await askPeer(peer, saved, path, body);
      if (!nodeMayBeElsewhere(a)) return a;
      // The node may have told another port during the call.
      if (peerPorts.ports[peer.ip] === saved) {
        delete peerPorts.ports[peer.ip];
        peerPorts.save();
      }
    }
    const known = found.get(peer.ip);
    if (known !== undefined) {
      const a = await askPeer(peer, known, path, body);
      if (!nodeMayBeElsewhere(a)) return a;
      found.delete(peer.ip);
    }
    const first = await askPeer(peer, peersAt(), path, body);
    if (!nodeMayBeElsewhere(first)) return first;
    const tries = await Promise.all(
      fallbackPorts(peersAt()).map(async (port) => ({
        port,
        a: await askPeer(peer, port, path, body),
      })),
    );
    const hit = tries.find((t) => fromNode(t.a));
    if (hit === undefined) return first;
    found.set(peer.ip, hit.port);
    return hit.a;
  };
  return {
    ask,
    portOf: (peer) => peerPorts.ports[peer.ip] ?? found.get(peer.ip) ?? peersAt(),
  };
}
