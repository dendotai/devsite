/**
 * devsite init — sets up this machine once for every project's dev URLs (ADR 0007): installs devsite.app when it is missing or older than the newest release, then runs the app's `setup` in this terminal, with init's flags.
 *
 * Run it as yourself, from any folder; a run as root is refused:
 *   bunx devsite init            # apply
 *   bunx devsite init --dry-run  # print the plan; touch nothing
 *
 * The Caddyfile helpers below are `uninstall`'s and the route tests', until those move into devsite.app (#225, #227).
 */
import { existsSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
// bun-types types every .html import as an HTMLBundle for Bun.serve; the text attribute gives the file's text, which `bun build` inlines into dist, so the package ships no asset file.
import nodeDownPage from "../../assets/node-down.html" with { type: "text" };
import { caddy } from "../caddy-admin";
import type { AdminOp, CaddyConfig } from "../caddy-json";
import { NODE_PORT } from "../client.mjs";
import { type CliContext, processContext } from "../context";
import { appNode, installApp, releaseToInstall, runAppCommand, userId } from "../devsite-app";
import { guardCaddyfileLines } from "../guard.mjs";
import type { KnownInstall } from "../install";
import { BOLD, CYAN, exec, GREEN, type Paint, RED } from "../io";
import { RELAYED_HEADER } from "../node-api";
import { rootCrtIn } from "../storage";

// Shorter than the 7-day intermediate, as Caddy's docs require (168h made each leaf end at the same second as its intermediate); 120h still outlasts a weekend with the machine asleep.
const LEAF_LIFETIME = "120h";

// The one line devsite ever puts in the user's Caddyfile. The trailing comment tags the line for humans; the match tolerates it moving or losing the comment.
const IMPORT_RE = /^import devsite\.d\/\*\.caddy(?:[ \t]+#.*)?$/m;

const SUDO_NOTE = {
  init: "it calls sudo itself for the steps that need it",
  uninstall: "it calls sudo itself for the steps that need it",
  "ca export": "it never needs sudo",
};

// init: as root, `brew services` would install a root service for a Caddy that runs as the user by default (ADR 0002), and every write would be root-owned; a root Caddy the user chose gets sudo for its own steps.
// ca export, as root, reads root's own Caddy storage when the Caddyfile has no `storage` line, and prints a root no device trusts.
export function refuseRoot(command: keyof typeof SUDO_NOTE, ctx: CliContext): boolean {
  // DEVSITE_UID lets tests take the root path without being root.
  if (userId(ctx) !== 0) return false;
  ctx.stderr.write(
    `devsite ${command} is running as root.\n` +
      `Run it as yourself, without sudo — ${SUDO_NOTE[command]}:\n` +
      `  bunx devsite ${command}\n`,
  );
  return true;
}

// A global options block is a bare `{` at column 0 (Caddy allows at most one, and it must precede every site block). Nested braces are indented in any conventionally formatted file, so the first column-0 `}` closes it.
function findGlobalBlock(
  text: string,
): { start: number; end: number; full: string; inner: string } | null {
  const m = text.match(/^\{[ \t]*\n([\s\S]*?)^\}[ \t]*(?:\n|$)/m);
  if (m?.index === undefined) return null;
  return { start: m.index, end: m.index + m[0].length, full: m[0], inner: m[1] ?? "" };
}

function storagePinLines(root: string): string[] {
  return [
    "\t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs",
    "\t# it (the always-on service vs a foreground process). Every device trusts",
    `\t# this one CA root: ${rootCrtIn(root)}`,
    "\tstorage file_system {",
    `\t\troot "${root}"`,
    "\t}",
  ];
}

// Caddy reads it on every machine: to-main on the pass through the Caddy's own route, passed on the request the main machine gets, which is never passed again.
const PASS_HEADER = "Devsite-Pass";

// Caddy signs a certificate for a devsite name at its first TLS handshake (`on_demand` in the route); it asks the node first, so a LAN host cannot make it sign one per name it sends.
const ASK_URL = `http://127.0.0.1:${NODE_PORT}/tls-allowed`;
function askLines(): string[] {
  return [
    "\t# devsite: Caddy asks the devsite node before it signs a certificate for a name.",
    "\ton_demand_tls {",
    `\t\task ${ASK_URL}`,
    "\t}",
  ];
}

// The snippet a site block of the user's own imports to take devsite's LAN guard in place of a default_bind. Its matcher name is devsite's, so it cannot clash with one in the user's block.
export function renderGuardFile(): string {
  return [
    "# devsite: `import devsite-guard` in a site block keeps the LAN out of it",
    "(devsite-guard) {",
    ...guardCaddyfileLines().map((l) => l.replace("@outside", "@devsite_outside")),
    "}",
    "",
  ].join("\n");
}

export const NODE_ROUTE_FILE = "node.caddy";

const HEREDOC_END = "HTML";

// The page goes into a Caddyfile heredoc that Caddy fills with placeholders, so a `{` followed by a name (`{env.X}` prints an env var) or a line equal to the heredoc's end must never reach it.
function heredocLines(page: string, indent: string): string[] {
  page.split("\n").forEach((line, i) => {
    const brace = line.match(/\{\S/)?.[0];
    if (brace !== undefined) {
      throw new Error(
        `assets/node-down.html line ${i + 1} holds \`${brace}\`, which Caddy reads as a placeholder`,
      );
    }
    if (line.trim() === HEREDOC_END) {
      throw new Error(
        `assets/node-down.html line ${i + 1} is \`${HEREDOC_END}\`, which ends the page early`,
      );
    }
  });
  // The page's comments are notes for its editor, not for a visitor.
  return page
    .replace(/<!--[\s\S]*?-->\n?/g, "")
    .replace(/\n$/, "")
    .split("\n")
    .map((line) => (line === "" ? "" : `${indent}${line}`));
}

// Caddy's one route for every devsite name: the LAN guard, then the node; when the node does not answer, Caddy passes the request to the main machine or answers the "node not running" page itself. page null answers one line of text, for the JSON printed to a Caddy with no Caddyfile. The page closes the connection: a browser keeps an open one whatever the DNS now says, so a phone would stay on this machine after another one took over (#110). Caddy closes HTTP/1.1 and HTTP/2 on that header but not HTTP/3, so Alt-Svc tells browsers not to use HTTP/3 for these names.
// A phone keeps the old DNS answer for up to about 20 s, so a machine whose node refused the connection passes the request to the machine Tailscale's DNS names. The pass goes through this Caddy's own route (Devsite-Pass: to-main), because an error inside handle_errors shows no page. A request that may have run is not passed: Caddy itself sends only a safe one (a GET) to the node again, and passes it when that try is refused. A passed answer other than a 502 keeps the connection open, because Chrome loses modules of a page when each answer closes it.
export function renderNodeRoute(page: string | null = nodeDownPage as unknown as string): string {
  const down =
    page === null
      ? [
          "\t\theader {",
          "\t\t\tAlt-Svc clear",
          "\t\t\tConnection close",
          "\t\t}",
          '\t\trespond "devsite: the devsite node does not answer — run bunx devsite doctor" 502',
        ]
      : [
          "\t\theader {",
          '\t\t\tContent-Type "text/html; charset=utf-8"',
          "\t\t\tCache-Control no-store",
          "\t\t\tAlt-Svc clear",
          "\t\t\tConnection close",
          "\t\t}",
          `\t\trespond <<${HEREDOC_END}`,
          ...heredocLines(page, "\t\t\t"),
          `\t\t\t${HEREDOC_END} 502`,
        ];
  return [
    "# devsite: the route for every devsite name, to the devsite node. init writes this file whole.",
    "*.internal, *.localhost {",
    "\ttls {",
    "\t\tissuer internal {",
    `\t\t\tlifetime ${LEAF_LIFETIME}`,
    "\t\t}",
    "\t\ton_demand",
    "\t}",
    ...guardCaddyfileLines(),
    `\t@to-main header ${PASS_HEADER} to-main`,
    "\treverse_proxy @to-main {",
    "\t\tdynamic a {",
    // The dot at the end: with no search domains, a DNS server that never replies costs 10 s for each nameserver in /etc/resolv.conf (20 s with Tailscale's two), not a minute.
    "\t\t\tname {host}.",
    "\t\t\tport 443",
    "\t\t\tresolvers 100.100.100.100",
    "\t\t\trefresh 1s",
    "\t\t\tversions ipv4",
    "\t\t}",
    "\t\theader_up Host {host}",
    `\t\theader_up ${PASS_HEADER} passed`,
    "\t\ttransport http {",
    "\t\t\ttls_server_name {host}",
    "\t\t\tdial_timeout 1500ms",
    "\t\t\ttls_timeout 1500ms",
    "\t\t}",
    "\t}",
    // Inside reverse_proxy, because Caddy runs a bare header line before the guard. A 101 goes past it, so a WebSocket still opens.
    `\treverse_proxy 127.0.0.1:${NODE_PORT} {`,
    "\t\t@answer status 2xx 3xx 4xx 5xx",
    "\t\thandle_response @answer {",
    "\t\t\theader >Alt-Svc clear",
    "\t\t\tcopy_response",
    "\t\t}",
    "\t}",
    "\thandle_errors 502 503 504 {",
    "\t\t@pass {",
    "\t\t\thost *.internal",
    `\t\t\tnot header ${PASS_HEADER} *`,
    `\t\t\tnot header ${RELAYED_HEADER} *`,
    `\t\t\texpression \`{http.error.message}.startsWith("dial tcp 127.0.0.1:${NODE_PORT}")\``,
    "\t\t}",
    "\t\thandle @pass {",
    "\t\t\treverse_proxy 127.0.0.1:443 {",
    "\t\t\t\theader_up Host {host}",
    `\t\t\t\theader_up ${PASS_HEADER} to-main`,
    "\t\t\t\ttransport http {",
    "\t\t\t\t\ttls_server_name {host}",
    "\t\t\t\t\ttls_insecure_skip_verify",
    "\t\t\t\t}",
    "\t\t\t\t@down status 502",
    "\t\t\t\thandle_response @down {",
    "\t\t\t\t\theader {",
    "\t\t\t\t\t\t>Alt-Svc clear",
    "\t\t\t\t\t\t>Connection close",
    "\t\t\t\t\t}",
    "\t\t\t\t\tcopy_response",
    "\t\t\t\t}",
    "\t\t\t\t@answer status 2xx 3xx 4xx 5xx",
    "\t\t\t\thandle_response @answer {",
    "\t\t\t\t\theader >Alt-Svc clear",
    "\t\t\t\t\tcopy_response",
    "\t\t\t\t}",
    "\t\t\t}",
    "\t\t}",
    "\t\thandle {",
    ...down.map((l) => (l === "" ? l : `\t${l}`)),
    "\t\t}",
    "\t}",
    "}",
    "",
  ].join("\n");
}

// One planned file operation; next === null deletes the file. rel is the diff's label: the path relative to the Caddyfile's directory, or the absolute path of a file outside it.
// generated: what a file devsite writes whole is; init names such a file in one line, and --dry-run prints its diff.
export type Change = { rel: string; abs: string; next: string | null; generated?: string };

let tmpSeq = 0;
const tmpFiles = new Set<string>();
export function writeTmp(content: string): string {
  const p = join(tmpdir(), `devsite.next.${process.pid}.${tmpSeq++}`);
  tmpFiles.add(p);
  writeFileSync(p, content);
  return p;
}

function removeTmpFiles() {
  for (const p of tmpFiles) rmSync(p, { force: true });
  tmpFiles.clear();
}

// A signal ends the process with no finally run, so each one removes the temp files first, then ends the process as the signal would have.
const EXIT_SIGNALS = ["SIGINT", "SIGTERM", "SIGHUP"] as const;
export async function removingTmpFiles<T>(run: () => Promise<T>): Promise<T> {
  const onSignal = (signal: NodeJS.Signals) => {
    removeTmpFiles();
    for (const s of EXIT_SIGNALS) process.removeListener(s, onSignal);
    process.kill(process.pid, signal);
  };
  for (const s of EXIT_SIGNALS) process.once(s, onSignal);
  try {
    return await run();
  } finally {
    for (const s of EXIT_SIGNALS) process.removeListener(s, onSignal);
    removeTmpFiles();
  }
}

// diff's contract: exit 0 identical, exit 1 different — a failed spawn or any other exit is trouble, and must never read as "there is a change" and walk toward a write over a diff nobody saw.
export function unifiedDiff(c: Change, ctx: CliContext): string {
  const current = existsSync(c.abs) ? c.abs : "/dev/null";
  const currentLabel = current === "/dev/null" ? "/dev/null" : c.rel;
  const next = c.next === null ? "/dev/null" : writeTmp(c.next);
  const nextLabel = c.next === null ? "/dev/null" : c.rel;
  const r = exec("diff", ["-u", "-L", currentLabel, "-L", nextLabel, current, next], ctx, true);
  if (r.error || r.status > 1) {
    throw new Error(`could not diff ${c.rel}: ${r.error?.message ?? `diff exited ${r.status}`}`);
  }
  return r.outRaw;
}

export function paintDiff(diff: string, paint: Paint): string {
  return diff
    .split("\n")
    .map((l) => {
      if (l.startsWith("+++ ") || l.startsWith("--- ")) return paint(BOLD, l);
      if (l.startsWith("@@")) return paint(CYAN, l);
      if (l.startsWith("+")) return paint(GREEN, l);
      if (l.startsWith("-")) return paint(RED, l);
      return l;
    })
    .join("\n");
}

// first: the Caddyfile before devsite ever touched it — created once, never written again. last: the Caddyfile before the latest write after the first.
export const caddyfileBackups = (userFile: string) => ({
  first: `${userFile}.pre-devsite`,
  last: `${userFile}.bak`,
});

export function reloadCommand(install: KnownInstall, userFile: string): string[] {
  const adapter = install.configKind === "caddyfile" ? ["--adapter", "caddyfile"] : [];
  return ["caddy", "reload", "--config", userFile, ...adapter];
}

// The live config, for the admin API requests planned against it: null for a Caddy with no config yet, undefined when the admin API does not answer.
export async function readLiveConfig(): Promise<CaddyConfig | null | undefined> {
  try {
    const res = await caddy("/config/", { signal: AbortSignal.timeout(2000) });
    return res.ok ? ((await res.json()) as CaddyConfig | null) : undefined;
  } catch {
    return undefined;
  }
}

export async function sendOps(ops: AdminOp[]) {
  for (const op of ops) {
    const payload =
      op.method === "DELETE"
        ? {}
        : { headers: { "content-type": "application/json" }, body: JSON.stringify(op.body) };
    const res = await caddy(op.path, {
      method: op.method,
      ...payload,
      signal: AbortSignal.timeout(10_000),
    });
    if (!res.ok) {
      throw new Error(
        `Caddy's admin API refused ${op.method} ${op.path} (HTTP ${res.status}): ${(await res.text()).trim()}`,
      );
    }
  }
}

// The Caddyfile with devsite's own lines deleted: the import line, each `import devsite-guard`, the ask, and the storage pin, each matched as init writes it, so a storage line or an ask of the user's own stays. A global options block left with nothing in it goes too.
// before: Caddyfile.pre-devsite. init re-renders a global block that holds only a storage line as its own pin, so a storage line there is the user's, and only devsite's comment above it goes.
export function caddyfileWithoutDevsite(text: string, before: string | null): string {
  const lines = text.split("\n");
  const trimmed = (i: number) => lines[i]?.trim();
  const userStorage = before !== null && /^[ \t]*storage\b/m.test(before);
  const drop = new Set<number>();
  lines.forEach((l, i) => {
    if (IMPORT_RE.test(l) || /^[ \t]*import[ \t]+devsite-guard(?:[ \t]+#.*)?[ \t]*$/.test(l)) {
      drop.add(i);
    }
  });
  const block = findGlobalBlock(text);
  if (block !== null) {
    const open = text.slice(0, block.start).split("\n").length - 1;
    const close = open + block.full.replace(/\n$/, "").split("\n").length - 1;
    const [askComment, askOpen, askLine, askClose] = askLines().map((l) => l.trim());
    const [pinComment1, pinComment2] = storagePinLines("").map((l) => l.trim());
    const range = (from: number, to: number) => {
      for (let i = from; i <= to; i++) drop.add(i);
    };
    for (let i = open + 1; i < close; i++) {
      if (trimmed(i) === askOpen && trimmed(i + 1) === askLine && trimmed(i + 2) === askClose) {
        range(trimmed(i - 1) === askComment ? i - 1 : i, i + 2);
      }
      if (
        trimmed(i) === "storage file_system {" &&
        /^root\s/.test(trimmed(i + 1) ?? "") &&
        trimmed(i + 2) === "}" &&
        trimmed(i - 3) === pinComment1 &&
        trimmed(i - 2) === pinComment2 &&
        trimmed(i - 1)?.startsWith("# this one CA root:")
      ) {
        range(i - 3, userStorage ? i - 1 : i + 2);
      }
    }
    let empty = true;
    for (let i = open + 1; i < close; i++) if (!drop.has(i) && trimmed(i) !== "") empty = false;
    if (empty) range(open, close);
  }
  // A deleted line between two blank lines leaves one blank line.
  const kept: string[] = [];
  for (let i = 0; i < lines.length; i++) {
    if (drop.has(i)) {
      while (drop.has(i + 1)) i++;
      if (kept.at(-1)?.trim() === "" && trimmed(i + 1) === "") i++;
      continue;
    }
    kept.push(lines[i] as string);
  }
  const next = kept.join("\n").replace(/^(?:[ \t]*\n)+/, "");
  return next.trim() === "" ? "" : `${next.trimEnd()}\n`;
}

type InitOptions = { dryRun: boolean; ca?: string; tailscaleSecret?: string; peerPort?: string };

// The flags of devsite.app's `setup`, which are init's own.
function setupArgs({ dryRun, ca, tailscaleSecret, peerPort }: InitOptions): string[] {
  return [
    ...(dryRun ? ["--dry-run"] : []),
    ...(ca === undefined ? [] : ["--ca", ca]),
    ...(tailscaleSecret === undefined ? [] : ["--tailscale-secret", tailscaleSecret]),
    ...(peerPort === undefined ? [] : ["--peer-port", peerPort]),
  ];
}

// init installs devsite.app when it is missing or older than the newest release, then runs the app's `setup` in this terminal, with init's flags (ADR 0007). --dry-run installs nothing: it names the app it would install, then runs the installed app's `setup --dry-run`.
export async function init(opts: InitOptions, ctx: CliContext = processContext()): Promise<number> {
  if (refuseRoot("init", ctx)) return 1;
  if (opts.dryRun) {
    const release = await releaseToInstall(ctx);
    if (release !== null) {
      ctx.stdout.write(
        `--dry-run: would install devsite.app ${release.version} in /Applications.\n`,
      );
    }
    if (!existsSync(appNode(ctx))) return 0;
  } else {
    await installApp(ctx);
  }
  return runAppCommand(["setup", ...setupArgs(opts)], ctx);
}
