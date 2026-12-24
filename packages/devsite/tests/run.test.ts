// In-process tests of the CLI surface: run(argv, ctx) → exit code (#9).
// The io context (#26) makes these pure: output lands in in-memory sinks, env is a plain value — no console spies, no env mutation. Spawn-based end-to-end coverage of the bin shim stays in cli.test.ts.
import { expect, test } from "vitest";

import pkg from "../package.json";
import { cli, makeSystemRoot, scriptedRunner } from "./helpers";

test("--help prints help to stdout and exits 0", async () => {
  const r = await cli(["--help"]);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Usage: devsite");
  expect(r.stdout).toContain("init");
  expect(r.stderr).toBe("");
});

test("-h is --help", async () => {
  const r = await cli(["-h"]);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Usage: devsite");
});

test("help as a word is a command too (the git/cargo convention)", async () => {
  const r = await cli(["help"]);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Usage: devsite");
  expect(r.stderr).toBe("");
});

test("--version prints package.json's version and exits 0", async () => {
  const r = await cli(["--version"]);
  expect(r.status).toBe(0);
  expect(r.stdout.trim()).toBe(pkg.version);
});

test("-v is --version", async () => {
  const r = await cli(["-v"]);
  expect(r.status).toBe(0);
  expect(r.stdout.trim()).toMatch(/^\d+\.\d+\.\d+$/);
});

test("version as a word is a command too", async () => {
  const r = await cli(["version"]);
  expect(r.status).toBe(0);
  expect(r.stdout.trim()).toMatch(/^\d+\.\d+\.\d+$/);
});

test("bare run prints usage to stderr and exits 1", async () => {
  const r = await cli([]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("Usage: devsite");
});

test("an unknown command exits 1 and names the command", async () => {
  const r = await cli(["frobnicate"]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("frobnicate");
  expect(r.stderr).toContain("Usage: devsite");
});

test.each(["constructor", "toString", "__proto__"])(
  "%s, a name every JavaScript object holds, is an unknown command too",
  async (name) => {
    const r = await cli([name]);
    expect(r.status).toBe(1);
    expect(r.stderr).toMatch(new RegExp(`^Unknown command: ${name}\\n\\nUsage: devsite`));
  },
);

test("an unknown flag exits 1 and names the flag — no silent real apply", async () => {
  const r = await cli(["init", "--dyr-run"]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("--dyr-run");
  expect(r.stderr).toContain("Usage: devsite");
});

test("a command flag outside its command is rejected: --dry-run needs init", async () => {
  const r = await cli(["--version", "--dry-run"]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("--dry-run");
  expect(r.stderr).toContain("Usage: devsite");
});

test("an extra positional after init exits 1 with usage", async () => {
  const r = await cli(["init", "extra"]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("Usage: devsite");
});

test("--help wins over the command and its arguments", async () => {
  const r = await cli(["init", "extra", "--help"]);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Usage: devsite");
});

test.each([["doctor"], ["uninstall"], ["ca", "export"]])(
  "%s %s runs in devsite.app, and its exit code is the CLI's",
  async (...words) => {
    const root = makeSystemRoot();
    const { runCommand, calls } = scriptedRunner(() => ({ status: 3 }));
    const argv = words.filter(Boolean);
    const r = await cli(argv, { runCommand, env: { DEVSITE_SYSTEM_ROOT: root } });
    expect(calls).toEqual([
      {
        cmd: `${root}/Applications/devsite.app/Contents/MacOS/devsite`,
        args: argv,
        capture: false,
      },
    ]);
    expect(r.status).toBe(3);
  },
);

test("a command of the app with no devsite.app names init, and exits 1", async () => {
  const r = await cli(["doctor"], { app: false });
  expect(r.stderr).toBe("devsite.app is not installed. Run `bunx devsite init`.\n");
  expect(r.status).toBe(1);
});

test("an app whose program cannot start exits 1", async () => {
  const { runCommand } = scriptedRunner(() => ({ status: 0, error: new Error("EACCES") }));
  expect((await cli(["doctor"], { runCommand })).status).toBe(1);
});

test("a command that throws a plain text still names its cause", async () => {
  const r = await cli(["doctor"], {
    runCommand: () => {
      throw "the terminal is gone";
    },
  });
  expect(r.stderr).toBe("\ndevsite doctor failed: the terminal is gone\n");
  expect(r.status).toBe(1);
});

test("--dry-run without a command is not an init: usage, exit 1", async () => {
  const r = await cli(["--dry-run"]);
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("Usage: devsite");
});
