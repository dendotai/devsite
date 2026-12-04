// devsite's own dnsmasq (ADR 0003): one root dnsmasq under devsite's LaunchDaemon, listening on this machine's Tailscale IP only and answering `.internal` with that IP, so the phone resolves dev URLs through Tailscale split DNS. A dnsmasq the user runs is never changed, and no /etc/resolver file is written.
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { INIT, type Result } from "./checks";
import type { CliContext } from "./context";
import { brewPrefix } from "./install";
import { exec, type RootCommand, xml } from "./io";
import type { PeerState } from "./node-api";
import { systemPath } from "./paths";
import { manualNote, type Settings } from "./settings";
import {
  readSplitDns,
  routeAnswers,
  type TailscaleIp,
  tailscaleDnsOff,
  tailscaleIp,
} from "./tailscale";

const LABEL = "ai.den.devsite.dnsmasq";
// Any name answers: devsite's config answers every `.internal` name.
const PROBE_NAME = "devsite-check.internal";

// about: what the file is, the line init prints in place of its diff, since devsite writes it whole.
type DnsFile = { abs: string; about: string; current: string | null; next: string };

export type Dnsmasq = {
  ip: string;
  // Homebrew's dnsmasq; null with no Homebrew on this machine.
  binary: string | null;
  installed: boolean;
  conf: DnsFile;
  watcher: DnsFile;
  plist: DnsFile;
  loaded: boolean;
  // The listen address of devsite's config on disk, when it names another IP.
  staleIp: string | null;
};

export function renderConf(ip: string): string {
  return [
    "# devsite's dnsmasq (ADR 0003): answers .internal with this machine's Tailscale IP, on that IP only.",
    "# `devsite init` rewrites this file when the Tailscale IP changes.",
    `listen-address=${ip}`,
    "bind-interfaces",
    "no-resolv",
    "no-hosts",
    "no-poll",
    // A Homebrew dnsmasq the user runs as root writes /var/run/dnsmasq.pid; an empty pid-file writes none.
    "pid-file=",
    `address=/internal/${ip}`,
    "",
  ].join("\n");
}

// The LaunchDaemon's program (ADR 0003). It starts a dnsmasq that exited only on the next settled change, so a failing dnsmasq never loops. zsh, because macOS's bash 3.2 takes no fractional read timeout.
export function renderWatcher(): string {
  return [
    "#!/bin/zsh -f",
    "# devsite's dnsmasq watcher (ADR 0003): runs dnsmasq while this machine has a Tailscale IP. `devsite init` writes this file.",
    "# Usage: dnsmasq-watcher.zsh <dnsmasq binary> <dnsmasq config>",
    "zmodload zsh/parameter",
    "dnsmasq=$1 conf=$2",
    "# Seconds with no notification before the watcher acts: one change sends a burst of them. DEVSITE_WATCHER_SETTLE is for tests.",
    // biome-ignore lint/suspicious/noTemplateCurlyInString: a zsh parameter expansion, not a JS template.
    "settle=${DEVSITE_WATCHER_SETTLE:-0.5}",
    "child= notifier=",
    "trap 'stop; [[ -n $notifier ]] && kill $notifier 2>/dev/null; exit 0' TERM INT",
    "",
    // `tailscale down` removes the address from the interface, though `tailscale ip -4` still reports it, so this test agrees with doctor's BackendState read (measured on macOS). A comment here, not in the script, so a change does not rewrite the installed watcher.
    "# Tailscale's IP is in 100.64.0.0/10; its utun interface name differs per machine.",
    "tailscale_up() {",
    "  ifconfig | grep -Eq '^[[:space:]]+inet 100\\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\\.'",
    "}",
    "",
    "# zsh's job table drops dnsmasq once it exits, so a reused PID never reads as dnsmasq.",
    // biome-ignore lint/suspicious/noTemplateCurlyInString: a zsh parameter expansion, not a JS template.
    'running() { [[ -n $child && " ${(v)jobstates} " == *":$child="* ]] }',
    "",
    "stop() {",
    "  running && { kill $child; wait $child }",
    "  child=",
    "}",
    "",
    "apply() {",
    "  if tailscale_up; then",
    "    running || { $dnsmasq --keep-in-foreground --conf-file=$conf & child=$! }",
    "  else",
    "    stop",
    "  fi",
    "}",
    "",
    "# A coprocess keeps scutil's stdin open, so it watches until the watcher stops it.",
    "coproc scutil",
    "notifier=$!",
    "print -p 'n.add State:/Network/Global/IPv4'",
    "print -p 'n.add State:/Network/Interface/[^/]+/IPv4 pattern'",
    "print -p 'n.watch'",
    "apply",
    "# Any line from scutil is a notification; the state is read after the burst ends.",
    "while read -p -r _; do",
    "  while read -p -r -t $settle _; do :; done",
    "  apply",
    "done",
    "# scutil ended with no SIGTERM: a non-zero exit makes launchd start the watcher again.",
    "stop",
    "exit 1",
    "",
  ].join("\n");
}

// The watcher starts and stops dnsmasq (ADR 0003). KeepAlive starts the watcher again only after a non-zero exit, which it gives when scutil ends; a SIGTERM exits 0, so a bootout stays stopped. launchd waits at least 10 s between starts.
export function renderPlist(binary: string, conf: string, watcher: string): string {
  return [
    '<?xml version="1.0" encoding="UTF-8"?>',
    '<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">',
    '<plist version="1.0">',
    "<dict>",
    "\t<key>Label</key>",
    `\t<string>${LABEL}</string>`,
    "\t<key>ProgramArguments</key>",
    "\t<array>",
    "\t\t<string>/bin/zsh</string>",
    "\t\t<string>-f</string>",
    `\t\t<string>${xml(watcher)}</string>`,
    `\t\t<string>${xml(binary)}</string>`,
    `\t\t<string>${xml(conf)}</string>`,
    "\t</array>",
    "\t<key>RunAtLoad</key>",
    "\t<true/>",
    "\t<key>KeepAlive</key>",
    "\t<dict>",
    "\t\t<key>SuccessfulExit</key>",
    "\t\t<false/>",
    "\t</dict>",
    "</dict>",
    "</plist>",
    "",
  ].join("\n");
}

function readOrNull(path: string): string | null {
  try {
    return readFileSync(path, "utf8");
  } catch {
    return null;
  }
}

// devsite's root-owned dnsmasq files.
export function dnsmasqPaths(ctx: CliContext) {
  const dir = systemPath(ctx.env, "Library", "Application Support", "devsite");
  return {
    conf: join(dir, "dnsmasq.conf"),
    watcher: join(dir, "dnsmasq-watcher.zsh"),
    plist: systemPath(ctx.env, "Library", "LaunchDaemons", `${LABEL}.plist`),
  };
}

function findDnsmasq(ip: string, ctx: CliContext): Dnsmasq {
  const prefix = brewPrefix(ctx);
  const binary = prefix === null ? null : join(prefix, "opt", "dnsmasq", "sbin", "dnsmasq");
  const { conf: confPath, watcher: watcherPath, plist: plistPath } = dnsmasqPaths(ctx);
  const confNow = readOrNull(confPath);
  const listen = confNow?.match(/^listen-address=(.+)$/m)?.[1]?.trim() ?? null;
  return {
    ip,
    binary,
    installed: binary !== null && existsSync(binary),
    conf: {
      abs: confPath,
      about: "devsite's dnsmasq config",
      current: confNow,
      next: renderConf(ip),
    },
    watcher: {
      abs: watcherPath,
      about: "devsite's dnsmasq watcher",
      current: readOrNull(watcherPath),
      next: renderWatcher(),
    },
    plist: {
      abs: plistPath,
      about: "devsite's dnsmasq LaunchDaemon",
      current: readOrNull(plistPath),
      next: renderPlist(binary ?? "dnsmasq", confPath, watcherPath),
    },
    loaded: isLoaded(ctx),
    staleIp: listen !== null && listen !== ip ? listen : null,
  };
}

// `launchctl print` reads the system domain without root: exit 0 loaded, 113 not.
function isLoaded(ctx: CliContext): boolean {
  return exec("launchctl", ["print", `system/${LABEL}`], ctx, true).status === 0;
}

// What answers on the Tailscale IP: an A record, the status of a reply with none (NXDOMAIN, REFUSED), or null when no server replies.
export function digAnswer(ip: string, ctx: CliContext): string | null {
  const r = exec("dig", [`@${ip}`, "+time=1", "+tries=1", PROBE_NAME, "A"], ctx, true);
  const a = r.out.match(/^\S+\s+\d+\s+IN\s+A\s+(\S+)$/m)?.[1];
  if (a !== undefined) return a;
  const status = r.out.match(/status: (\w+)/)?.[1];
  if (status === undefined) return null;
  return status === "NOERROR" ? "no address" : status;
}

// dscacheutil asks macOS's resolver, the path every app on the machine takes; dig would read only /etc/resolv.conf. The resolver waits about a minute for a nameserver that gives no reply, such as a split DNS route to a machine that is off.
function resolverAnswer(ctx: CliContext): string | null {
  const r = exec("dscacheutil", ["-q", "host", "-a", "name", PROBE_NAME], ctx, true, 3000);
  return r.out.match(/^ip_address:\s*(\S+)$/m)?.[1] ?? null;
}

const changed = (f: DnsFile) => f.current !== f.next;

function answerCheck(d: Dnsmasq, answer: string | null, manual: boolean): Result {
  const label = `dnsmasq on the Tailscale IP (${d.ip}) answers .internal with it`;
  if (answer === d.ip) return { state: "green", label };
  const heard = answer === null ? "no answer" : `answers ${answer}`;
  // No reply: devsite's dnsmasq is missing or stopped. An old IP in devsite's config: dnsmasq rereads its listen address only on a restart. Any other reply comes from a server that is not devsite's, which init leaves alone.
  if (answer !== null && d.staleIp === null) {
    return {
      state: "red",
      label,
      detail: `${heard}, from a DNS server that is not devsite's`,
      fix: `if it is your own dnsmasq, make it answer \`address=/internal/${d.ip}\`, or stop it listening on ${d.ip}`,
    };
  }
  if (manual) {
    return {
      state: "red",
      label,
      detail: heard,
      fix: `make a DNS server on ${d.ip}:53 answer .internal with ${d.ip}; ${manualNote("dnsmasq.run")}, so init runs no dnsmasq`,
    };
  }
  if (d.binary === null) {
    return {
      state: "red",
      label,
      detail: `${heard}, and devsite finds dnsmasq through Homebrew, which is not on this machine`,
      fix: `install Homebrew, then ${INIT}`,
    };
  }
  const stale =
    d.staleIp === null
      ? ""
      : `: devsite's config names ${d.staleIp}, the Tailscale IP before it changed`;
  return {
    state: "red",
    label,
    detail: heard + stale,
    fix: INIT,
    repair: "run-dnsmasq",
  };
}

// With Tailscale on, the machine asks through the split DNS route, which reaches the main machine's dnsmasq, and it answers with its own IP: this machine's IP when this machine is the main machine. With no reply from the dnsmasq above, this machine's lookup could only time out.
function resolverCheck(
  d: Dnsmasq,
  answer: string | null,
  peers: PeerState[],
  ctx: CliContext,
): Result {
  const split = readSplitDns(d.ip, ctx);
  const main = split.state === "elsewhere" && split.ips.length === 1 ? split.ips[0] : d.ip;
  const label = `this machine resolves .internal to ${main}`;
  if (answer === null) {
    return { state: "skipped", label, detail: `nothing answers on ${d.ip} yet` };
  }
  const resolved = resolverAnswer(ctx);
  if (resolved === main) return { state: "green", label };
  return {
    state: "red",
    label,
    detail: resolved === null ? "no answer" : `resolves to ${resolved}`,
    fix: resolverFix(answer === d.ip, routeAnswers(split, peers), ctx),
  };
}

function resolverFix(dnsmasqAnswers: boolean, routed: boolean, ctx: CliContext): string {
  if (!dnsmasqAnswers) return "see the dnsmasq check above";
  if (!routed) {
    return "the Tailscale split DNS route decides where this machine asks: see the Tailscale checks";
  }
  if (tailscaleDnsOff(ctx)) {
    return "Use Tailscale DNS is off, so this machine sends no lookup through the split DNS route: run `tailscale set --accept-dns=true`";
  }
  return "the split DNS route and dnsmasq both work, so this machine answers .internal another way: delete an /etc/resolver/internal file, or run `sudo killall -HUP mDNSResponder` to drop an earlier failed lookup";
}

export type DnsmasqProbe =
  | { tailscale: Exclude<TailscaleIp, { state: "ip" }>; dnsmasq: null; checks: Result[] }
  | { tailscale: Extract<TailscaleIp, { state: "ip" }>; dnsmasq: Dnsmasq; checks: Result[] };

// With no Tailscale IP, devsite runs no dnsmasq: a machine with no Tailscale gets no checks, a stopped Tailscale one skipped check.
// peers: the other machines' nodes, as this machine's node reaches them.
export function probeDnsmasq(
  settings: Settings,
  peers: PeerState[],
  ctx: CliContext,
): DnsmasqProbe {
  const tailscale = tailscaleIp(ctx);
  if (tailscale.state === "absent") return { tailscale, dnsmasq: null, checks: [] };
  if (tailscale.state === "no-ip") {
    const checks: Result[] = [
      {
        state: "skipped",
        label: "dnsmasq on the Tailscale IP answers .internal with it",
        detail: tailscale.why,
      },
    ];
    return { tailscale, dnsmasq: null, checks };
  }
  const dnsmasq = findDnsmasq(tailscale.ip, ctx);
  const manual = settings.dnsmasq.run === "manual";
  const heard = digAnswer(dnsmasq.ip, ctx);
  const answer = answerCheck(dnsmasq, heard, manual);
  return {
    tailscale,
    dnsmasq,
    checks: [answer, resolverCheck(dnsmasq, heard, peers, ctx)],
  };
}

export function describeDnsmasq(p: DnsmasqProbe): string {
  if (p.dnsmasq === null) {
    return p.tailscale.state === "absent"
      ? "none, Tailscale is not on this machine"
      : `none, ${p.tailscale.why}`;
  }
  const d = p.dnsmasq;
  if (d.conf.current === null) {
    return `devsite's config ${d.conf.abs} is not written; the Tailscale IP is ${d.ip}`;
  }
  return `devsite's config ${d.conf.abs}, listens on ${d.staleIp ?? d.ip}`;
}

export type DnsmasqPlan = {
  install: boolean;
  text: string;
  details: string[];
  files: { abs: string; about: string; next: string }[];
  // The root commands that install the files root-owned, then load or restart dnsmasq; a staged file's path comes from the caller.
  rootCommands: (stage: (content: string) => string) => RootCommand[];
};

// launchctl bootout returns before launchd has removed the job, and a bootstrap right after fails with "5: Input/output error", so the shell waits until the job is gone.
const UNLOAD_TRIES = 50;
function waitUntilUnloaded(): RootCommand {
  return Object.assign(
    [
      "sh",
      "-c",
      `i=0; while launchctl print system/${LABEL} >/dev/null 2>&1; do i=$((i+1)); [ $i -ge ${UNLOAD_TRIES} ] && exit 1; sleep 0.1; done`,
    ],
    { shown: `wait up to ${UNLOAD_TRIES / 10} s until launchd drops devsite's dnsmasq` },
  );
}

// One root step: write devsite's files when they differ, then load the LaunchDaemon, or restart dnsmasq so it rereads its config.
export function planDnsmasq(d: Dnsmasq): DnsmasqPlan {
  const files = [d.conf, d.watcher, d.plist]
    .filter(changed)
    .map((f) => ({ abs: f.abs, about: f.about, next: f.next }));
  const launchd: string[][] = [];
  if (d.loaded && changed(d.plist)) {
    launchd.push(["launchctl", "bootout", `system/${LABEL}`], waitUntilUnloaded());
  }
  if (!d.loaded || changed(d.plist)) {
    launchd.push(["launchctl", "bootstrap", "system", d.plist.abs]);
  } else {
    launchd.push(["launchctl", "kickstart", "-k", `system/${LABEL}`]);
  }
  // dnsmasq runs as root and reads its config as root, so both files are root-owned: a config the user could write would let any process of the user's run code as root.
  const rootCommands = (stage: (content: string) => string) => [
    ...(files.length > 0 ? [["install", "-d", "-m", "755", dirname(d.conf.abs)]] : []),
    ...files.map((f) => [
      "install",
      "-m",
      "644",
      "-o",
      "root",
      "-g",
      "wheel",
      stage(f.next),
      f.abs,
    ]),
    ...launchd,
  ];
  const details = [
    `devsite's LaunchDaemon ${d.plist.abs} runs dnsmasq as root with ${d.conf.abs} while this machine has a Tailscale IP: it listens on ${d.ip} only and answers .internal with ${d.ip}`,
    ...(d.staleIp === null
      ? []
      : [
          `the Tailscale IP changed from ${d.staleIp}; dnsmasq rereads it only on a restart, so sudo runs again`,
        ]),
  ];
  return {
    install: !d.installed,
    text:
      files.length > 0
        ? `run devsite's dnsmasq on ${d.ip}`
        : `restart devsite's dnsmasq on ${d.ip}`,
    details,
    files,
    rootCommands,
  };
}

// The root commands that stop devsite's dnsmasq and delete its files; null when none of them is left. A user's own dnsmasq is never touched (ADR 0003).
export function removeDnsmasqCommands(ctx: CliContext): RootCommand[] | null {
  const { conf, plist } = dnsmasqPaths(ctx);
  const dir = dirname(conf);
  const loaded = isLoaded(ctx);
  if (!loaded && !existsSync(plist) && !existsSync(dir)) return null;
  return [
    ...(loaded ? [["launchctl", "bootout", `system/${LABEL}`], waitUntilUnloaded()] : []),
    ["rm", "-f", plist],
    ["rm", "-rf", dir],
  ];
}
