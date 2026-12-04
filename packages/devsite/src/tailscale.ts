// Tailscale as init and doctor read it: this machine's Tailscale IP, and the split DNS route that sends the phone's `.internal` lookups to the main machine's dnsmasq. The node writes the route; init and doctor only read it.
import type { Result } from "./checks";
import type { CliContext } from "./context";
import { exec } from "./io";
import { secretState } from "./keychain";
import type { PeerState } from "./node-api";
import { nodeLog } from "./paths";

const TAILSCALE_APP_CLI = "/Applications/Tailscale.app/Contents/MacOS/Tailscale";
export const IPV4 = /^\d{1,3}(?:\.\d{1,3}){3}$/;
export const SPLIT_DNS_DOMAIN = "internal";
export const TRUST_CREDENTIALS_URL =
  "https://console.tailscale.com/admin/settings/trust-credentials";
const SPLIT_DNS_LABEL =
  "the Tailscale split DNS route for .internal points to a machine whose node answers";
const SECRET_LABEL =
  "the login Keychain holds the Tailscale OAuth client secret, so the devsite node can write the split DNS route";

// why and fix: the detail every check that needs the IP prints, and the fix line of the "Tailscale is up" check.
export type TailscaleIp =
  | { state: "absent" }
  | { state: "no-ip"; why: string; fix: string }
  | { state: "ip"; ip: string };

const NO_IP: TailscaleIp = {
  state: "no-ip",
  why: "Tailscale is down (no IP)",
  fix: "start Tailscale and log in",
};

// The machine App Store and standalone Tailscale apps put no `tailscale` on PATH; their CLI sits inside the app.
function tailscale(args: string[], ctx: CliContext) {
  const r = exec("tailscale", args, ctx, true);
  return r.error ? exec(TAILSCALE_APP_CLI, args, ctx, true) : r;
}

// A Tailscale switched off with `tailscale down` still reports its IP (`tailscale ip -4` too), so only BackendState "Running" counts as an IP in use.
export function tailscaleIp(ctx: CliContext): TailscaleIp {
  const r = tailscale(["status", "--json"], ctx);
  if (r.error) return { state: "absent" };
  let status: { BackendState?: unknown; Self?: { TailscaleIPs?: unknown } };
  try {
    status = JSON.parse(r.out);
  } catch {
    return NO_IP;
  }
  if (status.BackendState === "Stopped") {
    return {
      state: "no-ip",
      why: "Tailscale is switched off",
      fix: "switch Tailscale on in its menu, or run `tailscale up`",
    };
  }
  if (status.BackendState === "NeedsLogin" || status.BackendState === "NeedsMachineAuth") {
    return { state: "no-ip", why: "Tailscale needs a login", fix: "log in to Tailscale" };
  }
  const ips = Array.isArray(status.Self?.TailscaleIPs) ? status.Self.TailscaleIPs : [];
  const ip = ips.find((a): a is string => typeof a === "string" && IPV4.test(a));
  return status.BackendState !== "Running" || ip === undefined ? NO_IP : { state: "ip", ip };
}

// The `'Use Tailscale DNS' status` section of `tailscale dns status`: with it off (`--accept-dns=false`), this machine sends no lookup through the split DNS routes. A Tailscale that prints no such section counts as on.
export function tailscaleDnsOff(ctx: CliContext): boolean {
  const r = tailscale(["dns", "status"], ctx);
  return r.status === 0 && r.out.split("\n").some((l) => l.trim() === "Tailscale DNS: disabled.");
}

// The nameservers of the `internal` route, or null when `tailscale dns status` gives no answer. Its section reads `Split DNS Routes:`, then one `  - <domain> -> <nameserver>` line per nameserver; Tailscale marks the format as preliminary.
function splitDnsNameservers(ctx: CliContext): string[] | null {
  const r = tailscale(["dns", "status"], ctx);
  if (r.status !== 0) return null;
  const lines = r.out.split("\n");
  const start = lines.findIndex((l) => l.trim() === "Split DNS Routes:");
  if (start === -1) return [];
  const out: string[] = [];
  for (const l of lines.slice(start + 1)) {
    const m = l.match(/^\s*-\s+(\S+)\s+->\s+(\S+)\s*$/);
    if (m === null) {
      if (l.trim() === "" || /^\S/.test(l)) break;
      continue;
    }
    if (m[1]?.replace(/\.$/, "").toLowerCase() === SPLIT_DNS_DOMAIN && m[2]) out.push(m[2]);
  }
  return out;
}

// `tailscale status` lists one device per line: its Tailscale IP, then its name.
function deviceName(ip: string, ctx: CliContext): string | null {
  const r = tailscale(["status"], ctx);
  if (r.status !== 0) return null;
  for (const l of r.out.split("\n")) {
    const [addr, name] = l.trim().split(/\s+/);
    if (addr === ip && name) return name;
  }
  return null;
}

export type SplitDns =
  | { state: "this-machine" }
  | { state: "none" }
  | { state: "unreadable" }
  // The route names nameservers that are not this machine, each with its device's name when Tailscale lists it.
  | { state: "elsewhere"; ips: string[]; others: string[] };

export function readSplitDns(ip: string, ctx: CliContext): SplitDns {
  const nameservers = splitDnsNameservers(ctx);
  if (nameservers === null) return { state: "unreadable" };
  if (nameservers.length === 0) return { state: "none" };
  const others = nameservers.filter((n) => n !== ip);
  if (others.length === 0) return { state: "this-machine" };
  return {
    state: "elsewhere",
    ips: others,
    others: others.map((n) => {
      const name = deviceName(n, ctx);
      return name === null
        ? `${n}, another device's Tailscale IP`
        : `${n}, the Tailscale IP of ${name}`;
    }),
  };
}

// What `tailscale dns status` shows, for a route that is not this machine's alone.
export function splitDnsDetail(split: Exclude<SplitDns, { state: "this-machine" }>): string {
  switch (split.state) {
    case "none":
      return "no route";
    case "unreadable":
      return "`tailscale dns status` gave no answer";
    case "elsewhere":
      return `it points to ${split.others.join("; ")}`;
  }
}

// The other machine the route names, when its node answers on any protocol: that machine is the main machine, and its node relays to every other machine (#66).
function mainMachineOf(split: SplitDns, peers: PeerState[]): PeerState | undefined {
  return split.state === "elsewhere" && split.ips.length === 1
    ? peers.find((p) => p.ip === split.ips[0] && /-protocol$/.test(p.state))
    : undefined;
}

// The green cases of splitDnsCheck.
export function routeAnswers(split: SplitDns, peers: PeerState[]): boolean {
  return split.state === "this-machine" || mainMachineOf(split, peers) !== undefined;
}

function splitDnsCheck(
  ip: string,
  split: SplitDns,
  peers: PeerState[],
  secretHeld: boolean,
  ctx: CliContext,
): Result {
  if (split.state === "this-machine") {
    return { state: "green", label: `${SPLIT_DNS_LABEL} (this machine, ${ip})` };
  }
  const main = mainMachineOf(split, peers);
  if (main !== undefined) {
    return { state: "green", label: `${SPLIT_DNS_LABEL} (${main.machine}, ${main.ip})` };
  }
  const label = SPLIT_DNS_LABEL;
  const detail = splitDnsDetail(split);
  if (split.state === "unreadable") {
    return {
      state: "red",
      label,
      detail,
      fix: "update Tailscale, so `tailscale dns status` lists the split DNS routes",
    };
  }
  const log = nodeLog(ctx.env);
  if (!secretHeld) {
    return {
      state: "red",
      label,
      detail,
      fix: "the devsite node writes the route once the login Keychain holds the OAuth client secret: see the check above",
    };
  }
  return {
    state: "red",
    label,
    detail,
    fix:
      split.state === "none"
        ? `the devsite node writes the route within 10 s; its log says why it has not: ${log}`
        : `the devsite node takes the route over about 6 s after the machine it names stops answering; its log says why it has not: ${log}`,
  };
}

function secretCheck(ctx: CliContext): Result {
  const state = secretState(ctx);
  if (state === "devsite-app") return { state: "green", label: SECRET_LABEL };
  if (state === "any-program") {
    return {
      state: "red",
      label: SECRET_LABEL,
      detail: "stored the old way: the node cannot read it, and any program can",
      fix: "run `bunx devsite init`. It stores the secret again, so only devsite.app reads it with no prompt.",
      repair: "limit-secret",
    };
  }
  return {
    state: "red",
    label: SECRET_LABEL,
    detail: "no secret",
    fix: "run `bunx devsite init`. It asks for a Tailscale OAuth client secret and tells you where to create one.",
    repair: "tailscale-secret",
  };
}

// A machine with no Tailscale gets none: devsite runs no dnsmasq there. peers: the other machines' nodes, as this machine's node reaches them.
export function tailscaleChecks(t: TailscaleIp, peers: PeerState[], ctx: CliContext): Result[] {
  const upLabel = "Tailscale is up";
  if (t.state === "absent") return [];
  if (t.state === "no-ip") {
    return [
      { state: "red", label: upLabel, detail: t.why, fix: t.fix },
      { state: "skipped", label: SPLIT_DNS_LABEL, detail: t.why },
    ];
  }
  const split = readSplitDns(t.ip, ctx);
  const secret = secretCheck(ctx);
  return [
    { state: "green", label: `${upLabel}, with IP ${t.ip}` },
    secret,
    splitDnsCheck(t.ip, split, peers, secret.state === "green", ctx),
  ];
}
