// End-to-end tests of the CLI surface. Runs that stop before init installs devsite.app spawn the bin shim (src/cli.ts): the real process boundary — exit codes, stdout/stderr routing. Runs of init go in-process through dryRun(), because a spawned run would read this machine's devsite.app. In-process coverage of parse/dispatch lives in run.test.ts (#9).
import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { run } from "../src/run";
import { makeIo, makeRepo, makeSystemRoot, scratchCaddyfile } from "./helpers";

const CLI = join(import.meta.dir, "..", "src", "cli.ts");

// One scratch Homebrew prefix for the whole suite — nothing ever writes it.
const SCRATCH = scratchCaddyfile();

function devsite(args: string[], opts: { cwd?: string } = {}) {
  // An ambient DEVSITE_UID must never leak into a run.
  const env: Record<string, string | undefined> = {
    ...process.env,
    DEVSITE_BREW_PREFIX: join(SCRATCH, "..", ".."),
  };
  delete env.DEVSITE_UID;
  const r = spawnSync("bun", [CLI, ...args], { cwd: opts.cwd, encoding: "utf8", env });
  return { status: r.status, stdout: r.stdout, stderr: r.stderr };
}

async function dryRun(opts: { cwd: string; caddyfile?: string; uid?: string }) {
  const { ctx, stdout, stderr } = makeIo({ cwd: opts.cwd, caddyfile: opts.caddyfile });
  if (opts.uid !== undefined) ctx.env.DEVSITE_UID = opts.uid;
  const status = await run(["init", "--dry-run"], ctx);
  return { status, stdout: stdout.text(), stderr: stderr.text() };
}

// --- dispatch: nothing but `init` may reach the bootstrap ---

test("bare run prints usage and exits 1", async () => {
  const r = devsite([]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("Usage: devsite");
});

test("--help prints help to stdout and exits 0", async () => {
  const r = devsite(["--help"]);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Usage: devsite");
  expect(r.stdout).toContain("init");
});

test("--version prints the version and exits 0", async () => {
  const r = devsite(["--version"]);
  expect(r.status).toBe(0);
  expect(r.stdout.trim()).toMatch(/^\d+\.\d+\.\d+$/);
});

test("unknown subcommand prints usage and exits 1", async () => {
  const r = devsite(["frobnicate"]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("Usage: devsite");
});

test("unknown flag prints usage and exits 1 — a typo'd --dry-run must not apply", async () => {
  const r = devsite(["init", "--dyr-run"], { cwd: makeRepo() });
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("--dyr-run");
  expect(r.stderr).toContain("Usage: devsite");
});

// --- running as root: refuse, because devsite.app and every file the setup writes would be root-owned ---
// DEVSITE_UID pretends the uid so these run without actually being root.

test("init as root refuses", async () => {
  const r = await dryRun({ cwd: makeRepo(), uid: "0" });
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("devsite init is running as root");
  expect(r.stderr).toContain("without sudo");
});

test("an empty DEVSITE_UID export is not uid 0: the run stays a normal-user run", async () => {
  const r = await dryRun({ cwd: makeRepo(), uid: "" });
  expect(r.stderr).not.toContain("running as root");
});

// A stand-in devsite.app whose program writes its arguments and its stdin to `heard` and exits 3, under a scratch system root.
function standInApp() {
  const root = makeSystemRoot();
  const heard = join(root, "heard");
  const program = join(root, "Applications", "devsite.app", "Contents", "MacOS", "devsite");
  mkdirSync(dirname(program), { recursive: true });
  writeFileSync(program, `#!/bin/sh\n{ echo "$@"; cat; } > '${heard}'\nexit 3\n`);
  chmodSync(program, 0o755);
  return { root, heard };
}

test("doctor runs devsite.app's doctor, with its arguments, stdin, and exit code", () => {
  const app = standInApp();
  const r = spawnSync("bun", [CLI, "doctor"], {
    encoding: "utf8",
    input: "piped\n",
    env: { ...process.env, DEVSITE_SYSTEM_ROOT: app.root },
  });
  expect(readFileSync(app.heard, "utf8")).toBe("doctor\npiped\n");
  expect(r.status).toBe(3);
});

test("doctor with no devsite.app names init, and exits 1", () => {
  const r = spawnSync("bun", [CLI, "doctor"], {
    encoding: "utf8",
    env: { ...process.env, DEVSITE_SYSTEM_ROOT: makeSystemRoot() },
  });
  expect(r.stderr).toBe("devsite.app is not installed. Run `bunx devsite init`.\n");
  expect(r.status).toBe(1);
});

test("ca export runs devsite.app's ca export, with its exit code", () => {
  const app = standInApp();
  const r = spawnSync("bun", [CLI, "ca", "export"], {
    encoding: "utf8",
    input: "",
    env: { ...process.env, DEVSITE_SYSTEM_ROOT: app.root },
  });
  expect(readFileSync(app.heard, "utf8")).toBe("ca export\n");
  expect(r.status).toBe(3);
});
