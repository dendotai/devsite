// devsite's own dnsmasq on the Tailscale IP (ADR 0003): run(["init"]) on a set-up Caddy, per Tailscale and dnsmasq scenario. Each test reads what the command printed, which commands it ran, and its exit code; the sudo call runs nothing.
import { afterEach, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { processRunner } from "../src/context";
import { renderConf, renderPlist, renderWatcher } from "../src/dnsmasq";
import {
  type CommandCall,
  cli,
  fakeStdin,
  MISSING,
  makeApp,
  makeRepo,
  STORED_SECRET_ATTRS,
  scriptedRunner,
  storesSecret,
  writeSettings,
} from "./helpers";
import {
  mockAdmin,
  nodeRoute,
  pki,
  servedWhileUp,
  setUpMachine,
  snapshot,
  USER_CADDYFILE,
  useMachine,
  useNodeWith,
} from "./machine";
import { serving } from "./serving";
import { fakeSplitDnsApi, type Route, SECRET } from "./split-dns-api";
import { freePort, statusJson } from "./two-machines";

useMachine();

const IP = "100.90.1.2";
const OLD_IP = "100.90.9.9";
const LABEL = "ai.den.devsite.dnsmasq";
const SET_UP_CADDYFILE = USER_CADDYFILE;
const USER_CONF = "address=/lan/192.168.1.10\n";

// tailscale: what Tailscale's app CLI gives. dig: what answers .internal on the Tailscale IP before init's sudo call and after it: an address, a reply status with no address (NXDOMAIN), or null for no reply. resolver: what this machine's resolver gives.
type Net = {
  tailscale: "absent" | "no-ip" | string;
  // Tailscale is switched off (`tailscale down`): it still reports its IP, with BackendState Stopped.
  stopped?: boolean;
  dig?: string | null;
  digAfter?: string | null;
  resolver?: string | null;
  loaded?: boolean;
  // The nameservers of the split DNS route for .internal (default: this machine's IP), or null when `tailscale dns status` fails. devices: what `tailscale status` lists.
  route?: string[] | null;
  devices?: string;
  // The login Keychain holds no OAuth client secret until init stores one (default: it holds one). keychain: the folder the node's stand-in `security` reads, where init's store lands. api: the fake split DNS API, whose route `tailscale dns status` then shows.
  noSecret?: boolean;
  // The Keychain holds a secret stored before devsite.app stored it (#180), which `security -w` reads.
  oldSecret?: boolean;
  // devsite.app's binary fails to store the secret.
  storeFails?: boolean;
  keychain?: string;
  api?: { state: { route: string[] | null } };
  // routeLagMs: `tailscale dns status` shows a route the API took only this long after it first could, as Tailscale hands it to each device within seconds.
  routeLagMs?: number;
  onSudo?: () => void;
  onStore?: () => void;
};

type DnsmasqMachine = {
  prefix: string;
  dir: string;
  caddyfile: string;
  systemRoot: string;
  conf: string;
  watcher: string;
  plist: string;
  binary: string;
};

// A set-up Caddy, a scratch root for devsite's root-owned files, and a dnsmasq of the user's own config in the Homebrew prefix. dnsmasq: the formula is installed; files: devsite's dnsmasq files as init writes them for that IP; oldBinary: the LaunchDaemon names that dnsmasq binary instead; noWatcher: the watcher file is missing.
async function setUp(
  opts: { dnsmasq?: boolean; files?: string; oldBinary?: string; noWatcher?: boolean } = {},
): Promise<DnsmasqMachine> {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const systemRoot = mkdtempSync(join(tmpdir(), "devsite-system-"));
  makeApp(systemRoot);
  const conf = join(systemRoot, "Library", "Application Support", "devsite", "dnsmasq.conf");
  const watcher = join(dirname(conf), "dnsmasq-watcher.zsh");
  const plist = join(systemRoot, "Library", "LaunchDaemons", `${LABEL}.plist`);
  const binary = join(m.prefix, "opt", "dnsmasq", "sbin", "dnsmasq");
  writeFileSync(join(m.dir, "dnsmasq.conf"), USER_CONF);
  if (opts.dnsmasq) {
    mkdirSync(dirname(binary), { recursive: true });
    writeFileSync(binary, "");
  }
  if (opts.files !== undefined) {
    mkdirSync(dirname(conf), { recursive: true });
    mkdirSync(dirname(plist), { recursive: true });
    writeFileSync(conf, renderConf(opts.files));
    if (!opts.noWatcher) writeFileSync(watcher, renderWatcher());
    writeFileSync(plist, renderPlist(opts.oldBinary ?? binary, conf, watcher));
  }
  return {
    prefix: m.prefix,
    dir: m.dir,
    caddyfile: m.caddyfile,
    systemRoot,
    conf,
    watcher,
    plist,
    binary,
  };
}

// `tailscale dns status` with one `internal` line per nameserver.
function dnsStatus(...nameservers: string[]): string {
  return [
    "=== 'Use Tailscale DNS' status ===",
    "",
    "Tailscale DNS: enabled.",
    "",
    "=== MagicDNS configuration ===",
    "",
    "Split DNS Routes:",
    ...nameservers.map((n) => `  - internal                       -> ${n}`),
    "  - ts.net.                        -> 199.247.155.53",
    "",
    "Search Domains:",
    "  - example.ts.net",
    "",
  ].join("\n");
}

function runner(net: Net) {
  let sudoRan = false;
  let stored = false;
  // The route `tailscale dns status` shows, and since when the API holds another one.
  let shown: string[] | null = null;
  let changedAt: number | null = null;
  return scriptedRunner((c: CommandCall) => {
    if (c.cmd === "diff") return processRunner(c.cmd, c.args, { capture: c.capture });
    if (c.cmd === "openssl") return servedWhileUp(pki.served);
    if (c.cmd === "security" && c.args[0] === "find-generic-password") {
      if (net.noSecret && !stored) return { status: 44 };
      if (c.args.includes("-w")) return { stdout: `${SECRET}\n` };
      return { stdout: net.oldSecret && !stored ? "" : STORED_SECRET_ATTRS };
    }
    if (c.cmd.endsWith("/devsite.app/Contents/MacOS/devsite") && c.args[0] === "store-secret") {
      if (net.storeFails) return { status: 1 };
      stored = true;
      const secret = c.input?.trim() ?? "";
      if (net.keychain !== undefined) writeFileSync(join(net.keychain, "secret"), secret);
      net.onStore?.();
      return {};
    }
    if (c.cmd === "security") return {};
    if (c.cmd === "tailscale") return MISSING;
    if (c.cmd === "/Applications/Tailscale.app/Contents/MacOS/Tailscale") {
      if (net.tailscale === "absent") return MISSING;
      if (net.tailscale === "no-ip") return { status: 1 };
      if (c.args[0] === "status" && c.args[1] === "--json") {
        const BackendState = net.stopped ? "Stopped" : "Running";
        return {
          stdout: JSON.stringify({
            BackendState,
            Self: { TailscaleIPs: [net.tailscale, "fd7a::1"] },
          }),
        };
      }
      if (c.args[0] === "status") return { stdout: net.devices ?? "" };
      if (c.args[0] === "dns") {
        const route = shownRoute();
        if (route === null) return { status: 1 };
        return { stdout: dnsStatus(...route) };
      }
      return { stdout: `${net.tailscale}\n` };
    }
    if (c.cmd === "dig") {
      const answer = digNow();
      if (answer == null) {
        return { status: 9, stdout: ";; connection timed out; no servers could be reached\n" };
      }
      const address = /^[\d.]+$/.test(answer);
      return {
        stdout: [
          `;; ->>HEADER<<- opcode: QUERY, status: ${address ? "NOERROR" : answer}, id: 1`,
          ";devsite-check.internal.\t\tIN\tA",
          ...(address ? [`devsite-check.internal.\t0\tIN\tA\t${answer}`] : []),
          "",
        ].join("\n"),
      };
    }
    // With no split DNS route for .internal, the machine's resolver has nowhere to ask, so it gives no address. With no resolver given, a route to this machine alone gets what dnsmasq answers on the Tailscale IP.
    if (c.cmd === "dscacheutil") {
      const route = shownRoute() ?? [];
      const heard = digNow();
      const own = route.length === 1 && route[0] === net.tailscale && /^[\d.]+$/.test(heard ?? "");
      const resolved = net.resolver !== undefined ? net.resolver : own ? heard : null;
      return {
        stdout:
          resolved == null || route.length === 0 ? "" : `name: x\nip_address: ${resolved}\n\n`,
      };
    }
    if (c.cmd === "launchctl") return { status: net.loaded ? 0 : 113 };
    if (c.cmd === "sudo") {
      sudoRan = true;
      net.onSudo?.();
    }
    return {};
  });

  function digNow(): string | null | undefined {
    return sudoRan && net.digAfter !== undefined ? net.digAfter : net.dig;
  }

  // The nameservers `tailscale dns status` lists for .internal, or null when it fails.
  function shownRoute(): string[] | null {
    if (net.api) return lagged(net.api.state.route ?? []);
    return net.route === undefined ? [net.tailscale] : net.route;
  }

  function lagged(route: string[]): string[] {
    const lag = net.routeLagMs;
    if (lag === undefined || shown === null) shown = route;
    if (lag === undefined || route.join() === shown.join()) {
      changedAt = null;
      return shown;
    }
    changedAt ??= Date.now();
    if (Date.now() - changedAt >= lag) shown = route;
    return shown;
  }
}

// noBrew: `brew --prefix` gives nothing, as on a machine with no Homebrew. settings: the content of devsite's settings file.
async function devsite(
  argv: string[],
  m: DnsmasqMachine,
  net: Net,
  opts: {
    noBrew?: boolean;
    settings?: object;
    keys?: string[];
    tty?: boolean;
    // Standard input carries this text; the keys are pressed on the terminal.
    piped?: string;
    // The port the node calls other machines' nodes on.
    peerPort?: number;
  } = {},
) {
  const { runCommand, calls } = runner(net);
  const home = process.env.DEVSITE_USER_HOME ?? "";
  if (opts.settings !== undefined) writeSettings(home, opts.settings);
  const cwd = makeRepo();
  await useNodeWith({ web: { folder: join(cwd, "apps", "web") } }, { peerPort: opts.peerPort });
  const r = await cli(argv, {
    home,
    cwd,
    caddyfile: m.caddyfile,
    runCommand,
    stdin:
      opts.piped === undefined
        ? fakeStdin(opts.keys ?? "y", opts.tty ?? true)
        : fakeStdin(opts.piped, false),
    terminal: opts.piped === undefined ? null : fakeStdin(opts.keys ?? "y", true),
    env: {
      DEVSITE_SYSTEM_ROOT: m.systemRoot,
      ...(opts.noBrew ? { DEVSITE_BREW_PREFIX: "" } : {}),
    },
  });
  const ran = calls.filter((c) => c.cmd !== "diff").map((c) => [c.cmd, ...c.args].join(" "));
  // No scenario touches the user's dnsmasq config or /etc/resolver.
  for (const c of ran) {
    expect(c).not.toContain("/etc/resolver");
    expect(c).not.toContain(join(m.dir, "dnsmasq.conf"));
  }
  expect(readFileSync(join(m.dir, "dnsmasq.conf"), "utf8")).toBe(USER_CONF);
  const sudo = ran.filter((c) => c.startsWith("sudo"));
  return { ...r, ran, sudo, calls };
}

// --- no Tailscale ---

test("no Tailscale: init installs nothing @devsite-node", async () => {
  const m = await setUp();
  const before = snapshot(m.systemRoot);
  const i = await devsite(["init"], m, { tailscale: "absent" });
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.ran.filter((c) => /^(brew (?!services info)|launchctl)/.test(c))).toEqual([]);
  expect(i.sudo).toEqual([]);
  expect(snapshot(m.systemRoot)).toEqual(before);
  expect(i.status).toBe(0);
});

test("Tailscale gives no IP: init installs nothing @devsite-node", async () => {
  const m = await setUp();
  const i = await devsite(["init"], m, { tailscale: "no-ip" });
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.sudo).toEqual([]);
});

// --- a fresh install ---

test("a fresh install: init installs dnsmasq, writes devsite's config and LaunchDaemon, and loads it, in one sudo call @devsite-node", async () => {
  const m = await setUp();
  const r = await devsite(["init"], m, { tailscale: IP, digAfter: IP });
  const dry = await devsite(["init", "--dry-run"], m, { tailscale: IP });
  expect(r.stdout).toContain(`${m.conf} — devsite's dnsmasq config, new`);
  expect(r.stdout).toContain(`${m.watcher} — devsite's dnsmasq watcher, new`);
  expect(r.stdout).toContain(`${m.plist} — devsite's dnsmasq LaunchDaemon, new`);
  expect(r.stdout).not.toContain("relative paths are in");
  expect(r.stdout).toContain("Step 1 of 2: install dnsmasq with Homebrew");
  expect(r.stdout).toContain(`Step 2 of 2: run devsite's dnsmasq on ${IP}  [sudo]`);
  expect(r.stdout).toContain(
    `devsite's LaunchDaemon ${m.plist} runs dnsmasq as root with ${m.conf} while this machine has a Tailscale IP: it listens on ${IP} only and answers .internal with ${IP}`,
  );
  expect(dry.stdout).toContain(`+listen-address=${IP}`);
  expect(dry.stdout).toContain(`+address=/internal/${IP}`);
  expect(dry.stdout).toContain(`+\t\t<string>${m.binary}</string>`);
  expect(dry.stdout).toContain(`+\t\t<string>${m.watcher}</string>`);
  expect(dry.stdout).toContain("+coproc scutil");
  expect(dry.stdout).toContain("+\t\t<key>SuccessfulExit</key>\n+\t\t<false/>");
  expect(r.ran).toContain("brew install dnsmasq");
  expect(r.sudo).toHaveLength(1);
  const script = r.sudo[0] as string;
  expect(script).toContain(`install -d -m 755 '${dirname(m.conf)}'`);
  expect(script).toMatch(/install -m 644 -o root -g wheel \S+ '[^']+dnsmasq\.conf'/);
  expect(script).toMatch(/install -m 644 -o root -g wheel \S+ '[^']+dnsmasq-watcher\.zsh'/);
  expect(script).toContain(` ${m.plist} && launchctl bootstrap system ${m.plist}`);
  expect(script).not.toContain("bootout");
  expect(script).not.toContain("kickstart");
  // The run ends with the checks again: dnsmasq answers, and the machine's lookup goes where the split DNS route sends it.
  expect(r.stdout).toContain(`✓ dnsmasq on the Tailscale IP (${IP}) answers .internal with it`);
  expect(r.stdout).toContain(`✓ this machine resolves .internal to ${IP}`);
  expect(r.status).toBe(0);
});

test("a LaunchDaemon file that names another dnsmasq: init unloads it, waits until launchd drops it, and loads the new one @devsite-node", async () => {
  const m = await setUp({
    dnsmasq: true,
    files: IP,
    oldBinary: "/usr/local/opt/dnsmasq/sbin/dnsmasq",
  });
  const r = await devsite(["init"], m, {
    tailscale: IP,
    dig: null,
    digAfter: IP,
    resolver: IP,
    loaded: true,
  });
  const dry = await devsite(["init", "--dry-run"], m, {
    tailscale: IP,
    dig: null,
    resolver: IP,
    loaded: true,
  });
  expect(r.stdout).toContain(`${m.plist} — devsite's dnsmasq LaunchDaemon, rewritten`);
  expect(dry.stdout).toContain(`-\t\t<string>/usr/local/opt/dnsmasq/sbin/dnsmasq</string>`);
  expect(dry.stdout).toContain(`+\t\t<string>${m.binary}</string>`);
  const script = r.sudo[0] as string;
  expect(script).not.toContain("dnsmasq.conf'");
  expect(script).toContain(
    `${m.plist} && launchctl bootout system/${LABEL} && sh -c 'i=0; while launchctl print system/${LABEL} >/dev/null 2>&1;`,
  );
  expect(script).toMatch(/done' && launchctl bootstrap system \S+\.plist$/);
  expect(r.status).toBe(0);
});

// --- a set-up machine ---

test("a set-up machine: init asks nothing and runs no sudo @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const net: Net = { tailscale: IP, dig: IP, resolver: IP, loaded: true };
  const before = snapshot(m.systemRoot);
  const i = await devsite(["init"], m, net);
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.stdout).not.toContain("Apply these changes?");
  expect(i.sudo).toEqual([]);
  expect(snapshot(m.systemRoot)).toEqual(before);
  expect(i.status).toBe(0);
});

// --- a changed Tailscale IP ---

test("a changed Tailscale IP: init rewrites the config and restarts dnsmasq @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: OLD_IP });
  const net: Net = { tailscale: IP, dig: null, digAfter: IP, resolver: null, loaded: true };
  const i = await devsite(["init"], m, net);
  expect(i.stdout).toContain(`Step 1 of 1: run devsite's dnsmasq on ${IP}  [sudo]`);
  expect(i.stdout).toContain(
    `the Tailscale IP changed from ${OLD_IP}; dnsmasq rereads it only on a restart, so sudo runs again`,
  );
  const dry = await devsite(["init", "--dry-run"], m, net);
  expect(i.stdout).toContain(`${m.conf} — devsite's dnsmasq config, rewritten`);
  expect(dry.stdout).toContain(`-listen-address=${OLD_IP}`);
  expect(dry.stdout).toContain(`+listen-address=${IP}`);
  expect(i.ran).not.toContain("brew install dnsmasq");
  const script = i.sudo[0] as string;
  expect(script).toMatch(
    /dnsmasq\.conf' && launchctl kickstart -k system\/ai\.den\.devsite\.dnsmasq$/,
  );
  // The LaunchDaemon did not change, so it stays loaded.
  expect(script).not.toContain(".plist");
  expect(i.status).toBe(0);
});

test("devsite's files are current but dnsmasq gives no answer: init restarts it, with no write @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const r = await devsite(["init"], m, {
    tailscale: IP,
    dig: null,
    digAfter: IP,
    resolver: IP,
    loaded: true,
  });
  expect(r.stdout).toContain(`Step 1 of 1: restart devsite's dnsmasq on ${IP}  [sudo]`);
  expect(r.sudo).toEqual([
    `sudo -p \n  Password for sudo (%u):  sh -c launchctl kickstart -k system/${LABEL}`,
  ]);
  expect(r.status).toBe(0);
});

test("the watcher file is missing: init writes it and restarts the loaded LaunchDaemon @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP, noWatcher: true });
  const r = await devsite(["init"], m, {
    tailscale: IP,
    dig: null,
    digAfter: IP,
    resolver: IP,
    loaded: true,
  });
  expect(r.stdout).toContain(`Step 1 of 1: run devsite's dnsmasq on ${IP}  [sudo]`);
  const script = r.sudo[0] as string;
  expect(script).toMatch(
    /dnsmasq-watcher\.zsh' && launchctl kickstart -k system\/ai\.den\.devsite\.dnsmasq$/,
  );
  expect(script).not.toContain("dnsmasq.conf'");
  expect(r.status).toBe(0);
});

// --- a dnsmasq of the user's own on the Tailscale IP ---

test("a user dnsmasq answers .internal with the Tailscale IP: init adds no dnsmasq @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true });
  const net: Net = { tailscale: IP, dig: IP, resolver: IP };
  const before = snapshot(m.systemRoot);
  const i = await devsite(["init"], m, net);
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.sudo).toEqual([]);
  expect(snapshot(m.systemRoot)).toEqual(before);
});

test("a user dnsmasq answers .internal with another IP: init leaves it @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true });
  const net: Net = { tailscale: IP, dig: "127.0.0.1", resolver: "127.0.0.1" };
  const i = await devsite(["init"], m, net);
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.sudo).toEqual([]);
  expect(i.status).toBe(0);
});

test("a user dnsmasq answers .internal with NXDOMAIN: init runs no sudo @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true });
  const net: Net = { tailscale: IP, dig: "NXDOMAIN", resolver: null };
  const i = await devsite(["init"], m, net);
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.sudo).toEqual([]);
});

// --- the dnsmasq.run setting ---

test("dnsmasq.run is manual: init installs and runs no dnsmasq @devsite-node", async () => {
  const m = await setUp();
  const settings = { dnsmasq: { run: "manual" } };
  const before = snapshot(m.systemRoot);
  const i = await devsite(["init"], m, { tailscale: IP }, { settings });
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.ran.filter((c) => /^brew (?!services info)/.test(c))).toEqual([]);
  expect(i.sudo).toEqual([]);
  expect(snapshot(m.systemRoot)).toEqual(before);
  expect(i.status).toBe(0);
});

// --- the split DNS route: the node writes it with the OAuth client secret init stores (#110) ---

const OTHER_IP = "100.90.7.7";
const SET_UP: Net = { tailscale: IP, dig: IP, resolver: IP, loaded: true };
const SECRET_LABEL =
  "the login Keychain holds the Tailscale OAuth client secret, so the devsite node can write the split DNS route";
const ROUTE_LABEL =
  "the Tailscale split DNS route for .internal points to a machine whose node answers";
const SECRET_STEP =
  "store the Tailscale OAuth client secret in the login Keychain, so the devsite node writes the split DNS route";

const nodeEnvKeys = [
  "DEVSITE_FAKE_TAILSCALE",
  "DEVSITE_FAKE_SECURITY",
  "DEVSITE_TAILSCALE_API",
  "DEVSITE_DNSMASQ_AT",
  "DEVSITE_CADDY_AT",
];
const savedNodeEnv = Object.fromEntries(nodeEnvKeys.map((k) => [k, process.env[k]]));
afterEach(() => {
  for (const k of nodeEnvKeys) process.env[k] = savedNodeEnv[k];
});

// The node init talks to sees this machine (MacBook Pro at IP) and `peers` in its tailnet, reads its secret from an empty Keychain folder that init's store fills, and calls a fake split DNS API with `route`. dns: what this machine's dnsmasq answers, IP when left out.
async function nodeTailnet(
  route: Route,
  peers: { name: string; ip: string }[] = [],
  dns?: () => string | null,
) {
  const tailnet = mkdtempSync(join(tmpdir(), "devsite-tailnet-"));
  writeFileSync(
    join(tailnet, "status.json"),
    JSON.stringify(statusJson({ name: "MacBook Pro", ip: IP }, peers)),
  );
  const keychain = mkdtempSync(join(tmpdir(), "devsite-keychain-"));
  const api = fakeSplitDnsApi(route);
  process.env.DEVSITE_FAKE_TAILSCALE = tailnet;
  process.env.DEVSITE_FAKE_SECURITY = keychain;
  process.env.DEVSITE_TAILSCALE_API = api.url;
  Object.assign(process.env, await serving(IP, dns === undefined ? {} : { dns }));
  return { api, keychain };
}

test("no secret: --dry-run names the step that asks for it, and asks nothing @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const r = await devsite(["init", "--dry-run"], m, { ...SET_UP, noSecret: true, route: [] });
  expect(r.stdout).toContain(`Step 1 of 1: ${SECRET_STEP}  [manual]`);
  expect(r.stdout).toContain(
    "Create a Tailscale OAuth client: https://console.tailscale.com/admin/settings/trust-credentials",
  );
  expect(storesSecret(r.ran)).toEqual([]);
  expect(r.status).toBe(0);
});

test("the secret typed at the prompt goes to the login Keychain through stdin, never an argument, and the node writes this machine's IP into the route @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(null);
  const r = await devsite(
    ["init"],
    m,
    { ...SET_UP, noSecret: true, keychain, api },
    { keys: [`${SECRET}\r`] },
  );
  expect(r.stdout).not.toContain("Apply these changes?");
  expect(r.stdout).toContain("Tailscale OAuth client secret: \n");
  expect(r.stdout).not.toContain(SECRET);
  expect(storesSecret(r.ran)).toHaveLength(1);
  for (const c of r.ran) expect(c).not.toContain(SECRET);
  expect(r.stdout).toContain("Stored in the login Keychain.");
  expect(r.stdout).toContain(`The split DNS route for .internal names this machine (${IP}).`);
  expect(api.state.writes).toEqual([[IP]]);
  expect(r.stdout).toContain(`✓ ${SECRET_LABEL}`);
  expect(r.stdout).toContain(`✓ ${ROUTE_LABEL} (this machine, ${IP})`);
  expect(r.status).toBe(0);
});

const LIMIT_STEP =
  "store the Tailscale OAuth client secret again, so only devsite.app reads it with no prompt";

test("a secret stored before devsite.app stored it: init deletes it and has devsite.app store it again, through stdin, with no question @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(null);
  const r = await devsite(
    ["init"],
    m,
    { ...SET_UP, oldSecret: true, keychain, api },
    { keys: ["y"] },
  );
  expect(r.stdout).toContain(`Step 1 of 1: ${LIMIT_STEP}`);
  expect(r.stdout).not.toContain("Tailscale OAuth client secret: ");
  for (const c of r.ran) expect(c).not.toContain(SECRET);
  const deleted = r.ran.indexOf(
    "security delete-generic-password -s devsite -a tailscale-oauth-client-secret",
  );
  const stored = r.ran.indexOf(storesSecret(r.ran)[0] ?? "none");
  expect(deleted).toBeGreaterThan(-1);
  expect(stored).toBeGreaterThan(deleted);
  expect(r.stdout).toContain("Stored in the login Keychain.");
  expect(r.stdout).toContain(`The split DNS route for .internal names this machine (${IP}).`);
  expect(api.state.writes).toEqual([[IP]]);
  expect(r.stdout).toContain(`✓ ${SECRET_LABEL}`);
  expect(r.status).toBe(0);
});

test("when devsite.app fails to store the secret, security stores it again the old way through stdin, and init says so @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const r = await devsite(
    ["init"],
    m,
    { ...SET_UP, oldSecret: true, storeFails: true, route: [] },
    { keys: ["y"] },
  );
  expect(r.ran).toContain("security -i");
  for (const c of r.ran) expect(c).not.toContain(SECRET);
  expect(r.stderr + r.stdout).toContain(
    "devsite.app could not store the secret, so it stays in the login Keychain the old way, which any program reads",
  );
  expect(r.stdout).not.toContain("Stored in the login Keychain.");
});

test("a typed value that is no OAuth client secret asks again, and an empty line skips the step @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const r = await devsite(
    ["init"],
    m,
    { ...SET_UP, noSecret: true, route: [] },
    {
      keys: ["k123CNTRL\r", "\r"],
    },
  );
  expect(r.stdout).toContain(
    "That doesn't look like an OAuth client secret. It should start with tskey-client-.",
  );
  expect(r.stdout.match(/Tailscale OAuth client secret: /g)).toHaveLength(2);
  expect(r.stdout).toContain(
    "Skipped. This machine won't write the .internal route until you add the secret.",
  );
  expect(r.stdout).not.toContain("it ran and this is still red");
  expect(storesSecret(r.ran)).toEqual([]);
  expect(r.status).toBe(0);
});

test("--tailscale-secret - reads the secret from standard input and stores it, a stored one included @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet([OTHER_IP]);
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    { ...SET_UP, keychain, api },
    { piped: `${SECRET}\n`, keys: ["y"] },
  );
  expect(r.stdout).toContain(`Step 1 of 1: ${SECRET_STEP}`);
  expect(r.stdout).toContain("Apply these changes? [Y/n]");
  expect(r.stdout).toContain("Stored in the login Keychain.");
  expect(r.stdout).toContain(
    `The split DNS route for .internal names ${OTHER_IP}, which is none of your machines; this machine takes it over in about 6 s if no node answers there.`,
  );
  expect(storesSecret(r.ran)).toHaveLength(1);
  for (const c of r.ran) expect(c).not.toContain(SECRET);
  expect(r.status).toBe(0);
});

test("--tailscale-secret - stores the secret while Tailscale is down @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    { ...SET_UP, tailscale: "no-ip" },
    { piped: `${SECRET}\n`, keys: ["y"] },
  );
  expect(storesSecret(r.ran)).toHaveLength(1);
  expect(r.stdout).toContain("Stored in the login Keychain.");
});

test("--tailscale-secret - with no secret on standard input, or with a terminal there, changes nothing @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const junk = await devsite(["init", "--tailscale-secret", "-"], m, SET_UP, { piped: "hello\n" });
  expect(junk.stderr).toBe(
    "standard input needs one Tailscale OAuth client secret, which starts with tskey-client-; nothing changed.\n",
  );
  expect(junk.status).toBe(1);
  const tty = await devsite(["init", "--tailscale-secret", "-"], m, SET_UP);
  expect(tty.stderr).toBe(
    "--tailscale-secret - reads the secret from standard input. Pipe it in, for example from your password manager's command line.\n",
  );
  expect(tty.status).toBe(1);
  const both = await devsite(["init", "--tailscale-secret", "-", "--ca", "-"], m, SET_UP, {
    piped: `${SECRET}\n`,
  });
  expect(both.stderr).toBe(
    "--ca - and --tailscale-secret - both read standard input: run init once for each\n",
  );
  expect(both.status).toBe(1);
  expect(storesSecret([...junk.ran, ...tty.ran, ...both.ran])).toEqual([]);
});

const PIPE_SECRET_AND_APPLY = { piped: `${SECRET}\n`, keys: ["y"] };

test("a piped secret while the route names another machine: init names that machine, and writes nothing @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(["::1"], [{ name: "Mac mini", ip: "::1" }]);
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    { ...SET_UP, keychain, api },
    { ...PIPE_SECRET_AND_APPLY, peerPort: await freePort() },
  );
  expect(r.stdout).toContain(
    "  The split DNS route for .internal names Mac mini (::1); another machine takes it over when Mac mini goes.\n",
  );
  expect(api.state.writes).toEqual([]);
});

test("a stored secret the node does not read: init says so and names the node's log @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  // The store lands in no folder the node reads.
  const { api } = await nodeTailnet(null);
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    { ...SET_UP, api },
    PIPE_SECRET_AND_APPLY,
  );
  expect(r.stdout).toContain("Stored in the login Keychain.");
  expect(r.stdout).toMatch(
    / {2}The devsite node reads no secret from the login Keychain; its log: \S+\n/,
  );
  expect(api.state.writes).toEqual([]);
});

test("a node that does not answer after the store: init says so and names the node's log @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(null);
  const dead = await freePort();
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    {
      ...SET_UP,
      keychain,
      api,
      onStore: () => {
        process.env.DEVSITE_NODE = `http://127.0.0.1:${dead}`;
      },
    },
    PIPE_SECRET_AND_APPLY,
  );
  expect(r.stdout).toMatch(/ {2}The devsite node did not answer; its log: \S+\n/);
});

test("Tailscale's API gives the node no answer: init names why the node did not write the route @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(null);
  api.state.down = true;
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    { ...SET_UP, keychain, api },
    PIPE_SECRET_AND_APPLY,
  );
  expect(r.stdout).toMatch(
    / {2}The devsite node did not write the route: Tailscale's API gave no answer\. Its log: \S+\n/,
  );
});

test("a piped secret on a fresh machine: init reports the route after the sudo step that starts dnsmasq, so the node can take it @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true });
  let dnsmasqRuns = false;
  const { api, keychain } = await nodeTailnet(null, [], () => (dnsmasqRuns ? IP : null));
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    {
      tailscale: IP,
      dig: null,
      digAfter: IP,
      keychain,
      api,
      onSudo: () => {
        dnsmasqRuns = true;
      },
    },
    PIPE_SECRET_AND_APPLY,
  );
  const stored = r.stdout.indexOf("Stored in the login Keychain.");
  const sudo = r.stdout.lastIndexOf(`run devsite's dnsmasq on ${IP}  [sudo]`);
  expect(stored).toBeGreaterThan(-1);
  expect(sudo).toBeGreaterThan(stored);
  const reports = [...r.stdout.matchAll(/^ {2}The (?:split DNS route for|node ).*$/gm)];
  expect(reports.map((match) => match[0])).toEqual([
    `  The split DNS route for .internal names this machine (${IP}).`,
  ]);
  expect(reports[0]?.index).toBeGreaterThan(sudo);
  expect(api.state.writes).toEqual([[IP]]);
});

test("init waits for Tailscale to hand this machine its new route before the checks after the run @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(null);
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    { ...SET_UP, keychain, api, routeLagMs: 1500 },
    PIPE_SECRET_AND_APPLY,
  );
  expect(api.state.writes).toEqual([[IP]]);
  expect(r.stdout).toContain(`✓ ${ROUTE_LABEL} (this machine, ${IP})`);
});

test("init waits at most 10 s for Tailscale to hand this machine its new route @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const { api, keychain } = await nodeTailnet(null);
  let stored = 0;
  const r = await devsite(
    ["init", "--tailscale-secret", "-"],
    m,
    {
      ...SET_UP,
      keychain,
      api,
      routeLagMs: 60_000,
      onStore: () => {
        stored = Date.now();
      },
    },
    PIPE_SECRET_AND_APPLY,
  );
  expect(Date.now() - stored).toBeGreaterThanOrEqual(10_000);
  expect(Date.now() - stored).toBeLessThan(12_000);
  expect(r.stdout).toContain(`✗ ${ROUTE_LABEL}`);
  expect(r.status).toBe(0);
}, 20_000);

test("the machine's lookup gets a time limit, so a split DNS route to a machine that is off cannot stall init @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  // The route names a machine that is off, so the lookup it sends there gets no answer.
  const net: Net = {
    ...SET_UP,
    route: [OTHER_IP],
    resolver: null,
    devices: `${IP}  this-machine  dev@  macOS  -\n${OTHER_IP}  other-machine  dev@  macOS  -\n`,
  };
  const r = await devsite(["init"], m, net);
  const lookup = r.calls.find((c) => c.cmd === "dscacheutil");
  expect(lookup?.timeoutMs).toBe(3000);
});

test("a command past its time limit is stopped and reads as failed", () => {
  const started = Date.now();
  const r = processRunner("sleep", ["5"], { capture: true, timeoutMs: 100 });
  expect(Date.now() - started).toBeLessThan(2000);
  expect(r.status).not.toBe(0);
});

test("Tailscale is switched off but still reports its IP: init runs no sudo @devsite-node", async () => {
  const m = await setUp({ dnsmasq: true, files: IP });
  const net = { tailscale: IP, stopped: true, dig: null, resolver: null, loaded: true };
  const i = await devsite(["init"], m, net);
  expect(i.stdout).toContain("Nothing to do: init changed nothing.");
  expect(i.sudo).toEqual([]);
});
