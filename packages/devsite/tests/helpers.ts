// Shared fixtures for the CLI and Vite-plugin test suites.
// The setup import is a belt-and-braces double of the bunfig.toml preload: its scratch home holds even when bun test runs from a cwd where bunfig.toml is not picked up.
import "./setup";
import { EventEmitter } from "node:events";
import {
  appendFileSync,
  existsSync,
  mkdirSync,
  mkdtempSync,
  readFileSync,
  rmSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { Readable } from "node:stream";
import type { Plugin } from "vite";
import pkg from "../package.json";
import { type CliContext, type CommandResult, processRunner } from "../src/context";
import { SECRET_COMMENT } from "../src/keychain";
import { run } from "../src/run";
import { runningCaddy } from "./machine";
import { testNodeProgram } from "./node-helpers";

export function sink() {
  const chunks: string[] = [];
  return {
    write(chunk: string) {
      chunks.push(chunk);
      return true;
    },
    text: () => chunks.join(""),
  };
}

// A stdin pre-loaded with `input`, posing as a TTY (or not) — what the interactive confirm flow reads. Each string of an array is one key press.
export function fakeStdin(input: string | string[], isTTY: boolean) {
  const s = Readable.from(typeof input === "string" ? [input] : input) as Readable & {
    isTTY?: boolean;
  };
  s.isTTY = isTTY;
  Object.assign(s, { keys: typeof input === "string" ? [input] : input });
  return s;
}

export type IoOpts = {
  cwd?: string;
  // A Caddyfile at <prefix>/etc/Caddyfile: the run sees <prefix> as the Homebrew prefix.
  caddyfile?: string;
  // The home devsite's files hang from: ~/Library/Application Support/devsite/config.json and the rest.
  home?: string;
  stdin?: CliContext["stdin"];
  // The terminal init asks its questions on when stdin carries data (`init --ca -`); null: no terminal.
  terminal?: CliContext["stdin"] | null;
  runCommand?: CliContext["runCommand"];
  env?: CliContext["env"];
  // false: no devsite.app in the scratch /Applications.
  app?: boolean;
  // The stand-in for codesign: whether devsite's Team ID signed the app it checks; by default it did.
  signed?: (app: string) => boolean;
};

// A stand-in devsite.app at <root>/Applications whose node executable leads to the program the test nodes run from (tests/node-helpers.ts), so the node reads as running from the app.
// node: another program for the app to lead to.
export function makeApp(root: string, version: string = pkg.version, node = testNodeProgram()) {
  return writeApp(join(root, "Applications", "devsite.app"), version, node);
}

export function writeApp(app: string, version: string, node = testNodeProgram()) {
  const contents = join(app, "Contents");
  mkdirSync(join(contents, "MacOS"), { recursive: true });
  writeFileSync(
    join(contents, "Info.plist"),
    `<plist><dict><key>CFBundleShortVersionString</key>\n\t<string>${version}</string></dict></plist>`,
  );
  rmSync(join(contents, "MacOS", "devsite"), { force: true });
  symlinkSync(node, join(contents, "MacOS", "devsite"));
  return app;
}

// A CliContext over in-memory io. The env holds only the scratch prefix and the home tests/setup.ts points at, so an ambient DEVSITE_UID can never leak in.
export function makeIo(opts: IoOpts = {}) {
  const stdout = sink();
  const stderr = sink();
  const env: CliContext["env"] = {
    DEVSITE_BREW_PREFIX: dirname(dirname(opts.caddyfile ?? scratchCaddyfile())),
    DEVSITE_USER_HOME: opts.home ?? process.env.DEVSITE_USER_HOME,
    DEVSITE_RELEASE_URL: process.env.DEVSITE_RELEASE_URL,
    // The root-owned paths (devsite's dnsmasq files, /Applications) point at a scratch dir, so no run reads this machine's real /Library or apps.
    DEVSITE_SYSTEM_ROOT: makeSystemRoot(),
    ...opts.env,
  };
  const ctx: CliContext = {
    stdout,
    stderr,
    stdin: opts.stdin ?? fakeStdin("", false),
    terminal: () => opts.terminal ?? null,
    cwd: opts.cwd ?? makeEmptyRepo(),
    env,
    runCommand: runningCaddy(
      signedApps(opts.runCommand ?? quietRunner().runCommand, opts.signed),
      env,
    ),
  };
  const root = ctx.env.DEVSITE_SYSTEM_ROOT as string;
  if (opts.app !== false && !existsSync(join(root, "Applications", "devsite.app"))) makeApp(root);
  return { ctx, stdout, stderr };
}

// codesign answers before the test's runner, so every runner sees devsite's app as signed unless the test says otherwise.
function signedApps(
  inner: CliContext["runCommand"],
  signed: (app: string) => boolean = () => true,
): CliContext["runCommand"] {
  return (cmd, args, opts) =>
    cmd === "codesign"
      ? { status: signed(args.at(-1) ?? "") ? 0 : 3, stdout: "" }
      : inner(cmd, args, opts);
}

export type CommandCall = {
  cmd: string;
  args: string[];
  capture: boolean;
  timeoutMs?: number;
  input?: string;
};

// What `security find-generic-password` prints for the secret devsite.app stored: its attributes, the comment that marks the item among them.
export const STORED_SECRET_ATTRS = `    "icmt"<blob>="${SECRET_COMMENT}"\n`;

// The calls of devsite.app's node binary that store the secret.
export const storesSecret = (ran: string[]) =>
  ran.filter((c) => c.endsWith("/devsite.app/Contents/MacOS/devsite store-secret"));

// What spawnSync gives for a command that is not on PATH.
export const MISSING: Partial<CommandResult> = {
  status: 1,
  error: Object.assign(new Error("spawnSync ENOENT"), { code: "ENOENT" }),
};

// diff runs for real; every other command fails as if missing, so no test reads this machine's processes, Homebrew, or Caddy.
export function quietRunner(
  answer: (call: CommandCall) => Partial<CommandResult> | null = () => null,
) {
  return scriptedRunner((c) => {
    const scripted = answer(c);
    if (scripted !== null) return scripted;
    if (c.cmd === "diff") return processRunner(c.cmd, c.args, { capture: c.capture });
    return MISSING;
  });
}

// Runs nothing and records each call; a field the answer leaves out reads as exit 0 with empty stdout.
export function scriptedRunner(answer: (call: CommandCall) => Partial<CommandResult>) {
  const calls: CommandCall[] = [];
  const runCommand: CliContext["runCommand"] = (cmd, args, { capture, timeoutMs, input }) => {
    const call = { cmd, args, capture, timeoutMs, input };
    calls.push(call);
    return { status: 0, stdout: "", ...answer(call) };
  };
  return { runCommand, calls };
}

// One in-process CLI invocation: argv in, exit code + captured output out.
export async function cli(argv: string[], opts: IoOpts = {}) {
  const { ctx, stdout, stderr } = makeIo(opts);
  const status = await runAndRecordScenario(argv, ctx);
  return { status, stdout: stdout.text(), stderr: stderr.text() };
}

// run(), plus a record of the run in the file DEVSITE_SCENARIOS_FILE names (`bun run scenarios`), so every flow's words can be read as one transcript.
export async function runAndRecordScenario(argv: string[], ctx: CliContext): Promise<number> {
  const scenario = process.env.DEVSITE_SCENARIOS_FILE ? currentTest() : undefined;
  const status = await run(argv, ctx);
  const out = process.env.DEVSITE_SCENARIOS_FILE;
  if (out && scenario) {
    // With --ca or --tailscale-secret, stdin carried the value, and the keys were pressed on the terminal.
    const piped = argv.includes("--ca") || argv.includes("--tailscale-secret");
    const keyed = piped ? ctx.terminal() : ctx.stdin;
    const keys = (keyed as { keys?: string[] } | null)?.keys?.filter((k) => k !== "");
    const block = [
      `$ devsite ${argv.join(" ")}${keys?.length ? `   (keys: ${keys.map((k) => JSON.stringify(k)).join(" ")})` : ""}`,
      (ctx.stdout as ReturnType<typeof sink>).text?.() ?? "",
      (ctx.stderr as ReturnType<typeof sink>).text?.() ?? "",
      `(exit ${status})`,
    ].join("\n");
    recordScenario(out, scenario, readablePaths(adminAsCaddyDefault(block)));
  }
  return status;
}

const SAME_OUTPUT_HEADING = "The same output in:\n";
const FENCE = "```text\n";

// Adds one run's record to the scenarios file. A run whose output an earlier record shows, the node's pid aside, adds its title to that record's list instead, so the file shows each output once.
export function recordScenario(file: string, title: string, block: string) {
  const fence = `${FENCE}${block}\n\`\`\`\n`;
  const text = existsSync(file) ? readFileSync(file, "utf8") : "";
  // A record starts after the closing fence of the one before, so a printed line that starts with ## stays inside its record.
  const records = text.split(/(?<=^```\n)(?=## )/m).filter((r) => r !== "");
  const withoutNodePid = (s: string) => s.replace(/(— devsite \S+, pid )\d+/g, "$1");
  const i = records.findIndex(
    (r) => withoutNodePid(r.slice(r.indexOf(FENCE))).trimEnd() === withoutNodePid(fence).trimEnd(),
  );
  const record = records[i];
  if (record === undefined) {
    appendFileSync(file, `## ${title}\n\n${fence}`);
    return;
  }
  const at = record.indexOf(FENCE);
  const titles = record.slice(0, at);
  if (titles.startsWith(`## ${title}\n`) || titles.includes(`\n- ${title}\n`)) return;
  const head = titles.includes(SAME_OUTPUT_HEADING)
    ? titles.slice(0, -1)
    : `${titles}${SAME_OUTPUT_HEADING}`;
  records[i] = `${head}- ${title}\n\n${record.slice(at)}`;
  writeFileSync(file, records.join(""));
}

// The title of the test that is running, read from its source: bun:test exposes no test name. The outermost frame in a test file is the test's own callback; the nearest `test(` above that line holds the title.
function currentTest(): string | undefined {
  const frames = [
    ...(new Error().stack ?? "").matchAll(/(\/[^\s()]+\/tests\/[^/]+\.test\.ts):(\d+)/g),
  ];
  const last = frames.at(-1);
  if (last === undefined) return undefined;
  const [, file, line] = last as unknown as [string, string, string];
  const lines = readFileSync(file, "utf8").split("\n");
  for (let i = Number(line) - 1; i >= 0; i--) {
    const m = /^\s*test\(\s*(?:["'`](.*)["'`],)?\s*$|^\s*test\(\s*["'`](.*?)["'`],/.exec(
      lines[i] ?? "",
    );
    if (m === null) continue;
    const title = m[2] ?? m[1] ?? lines[i + 1]?.trim().replace(/^["'`]|["'`],$/g, "");
    // The tags that pick a test's suite (checks/README.md) are no part of the flow a scenario shows.
    return `${basename(file)}: ${title?.replace(/ @(devsite-node|caddy)\b/g, "")}`;
  }
  return undefined;
}

// The admin API a test points at (a mock's port, or setup.ts's closed one) reads as the address Caddy's admin API takes by default.
function adminAsCaddyDefault(text: string): string {
  const admin = process.env.DEVSITE_CADDY_ADMIN;
  return admin === undefined
    ? text
    : text.replace(
        new RegExp(`${admin.replaceAll(".", "\\.")}(?!\\d)`, "g"),
        "http://localhost:2019",
      );
}

// Scratch dirs read as the machine paths they stand for.
function readablePaths(text: string): string {
  const names: Record<string, string> = {
    prefix: "/opt/homebrew",
    home: "~",
    repo: "~/Projects/web",
    empty: "~/Projects/empty",
    system: "",
  };
  return text
    .replace(
      /(?:\/private)?\/(?:var\/folders\/[^/\s]+\/[^/\s]+\/T|tmp)\/(?:devsite-run-[A-Za-z0-9]+\/)?devsite-([a-z]+)(?:-default)?-[A-Za-z0-9]+/g,
      (_, kind: string) => names[kind] ?? `<${kind}>`,
    )
    .replace(
      /(?:\/private)?\/var\/folders\/[^/\s]+\/[^/\s]+\/T\/(?:devsite-run-[A-Za-z0-9]+\/)?/g,
      "$TMPDIR/",
    );
}

// A throwaway repo whose apps/web/package.json declares a devSite name.
export function makeRepo(name = "web", project = "web") {
  const repo = mkdtempSync(join(tmpdir(), "devsite-repo-"));
  mkdirSync(join(repo, "apps", "web"), { recursive: true });
  writeFileSync(
    join(repo, "apps", "web", "package.json"),
    JSON.stringify({ name: project, devSite: { name } }),
  );
  return repo;
}

// A scratch / for the root-owned paths and /Applications; a scenario prints it as /.
export function makeSystemRoot() {
  return mkdtempSync(join(tmpdir(), "devsite-system-"));
}

// A throwaway directory with no devSite route anywhere.
export function makeEmptyRepo() {
  return mkdtempSync(join(tmpdir(), "devsite-empty-"));
}

// A fresh scratch home for a test that reads what devsite wrote there.
export function makeHome() {
  return mkdtempSync(join(tmpdir(), "devsite-home-"));
}

// A settings file in a home, as ~/Library/Application Support/devsite/config.json.
export function writeSettings(home: string, settings: object) {
  const dir = join(home, "Library", "Application Support", "devsite");
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "config.json"), JSON.stringify(settings));
}

// A Caddyfile path at etc/Caddyfile of a fresh scratch Homebrew prefix. Starts nonexistent; suites that only dry-run share one, the round-trip suite writes and patches it.
export function scratchCaddyfile() {
  const etc = join(mkdtempSync(join(tmpdir(), "devsite-prefix-")), "etc");
  mkdirSync(etc);
  return join(etc, "Caddyfile");
}

// A throwaway Vite root; pkg (when given) becomes its package.json.
export function makeViteRoot(pkg?: object) {
  const root = mkdtempSync(join(tmpdir(), "devsite-vite-"));
  if (pkg !== undefined) writeFileSync(join(root, "package.json"), JSON.stringify(pkg));
  return root;
}

export function viteConfigHook(plugin: Plugin) {
  const hook = plugin.config;
  if (typeof hook !== "function") throw new Error("config hook is not callable");
  // The hook never reads `this`; bind once so call sites stay plain (its declared thisArg is Vite's ConfigPluginContext, which no test builds).
  return hook.bind(plugin as never);
}

export function viteConfigureServerHook(plugin: Plugin) {
  const hook = plugin.configureServer;
  if (typeof hook !== "function") throw new Error("configureServer hook is not callable");
  return hook.bind(plugin as never);
}

// A fake Vite dev server: an EventEmitter posing as httpServer with a fixed bound port, plus the captured logger output.
export function fakeViteServer(port: number) {
  const httpServer = new EventEmitter() as EventEmitter & { address: () => { port: number } };
  httpServer.address = () => ({ port });
  const infos: string[] = [];
  const warns: string[] = [];
  const errors: string[] = [];
  const state = { closed: false };
  return {
    httpServer,
    infos,
    warns,
    errors,
    state,
    server: {
      httpServer,
      close: async () => {
        state.closed = true;
      },
      config: {
        logger: {
          info: (m: string) => infos.push(m),
          warn: (m: string) => warns.push(m),
          error: (m: string) => errors.push(m),
        },
      },
    },
  };
}
