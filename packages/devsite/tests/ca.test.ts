// `devsite ca export`: one CA root for every machine, moved through a pipe into `devsite init --ca -` on another one. run() over a scratch Caddy storage, the test CAs, and a scripted runner.
import { expect, test } from "bun:test";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { processRunner } from "../src/context";
import {
  type CommandCall,
  cli,
  fakeStdin,
  MISSING,
  makeHome,
  makeRepo,
  scriptedRunner,
  writeSettings,
} from "./helpers";
import {
  type Machine,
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

useMachine();

const local = (m: Machine) => join(m.storage, "pki", "authorities", "local");

// Caddy serves a chain from the root in its storage, as it does after the restart an import runs.
function servedNow(m: Machine): string {
  const crt = join(local(m), "root.crt");
  return existsSync(crt) && readFileSync(crt, "utf8") === pki.otherRoot
    ? pki.otherServed
    : pki.served;
}

// caddy: a Caddy process ps shows that `brew services` did not start (user, and ppid 1 for launchd).
type Answers = {
  served?: string;
  trusted?: boolean;
  brewServices?: boolean;
  caddy?: { user: string };
};

// brewServices: Caddy runs from the scratch prefix under `brew services`; otherwise no Caddy process shows in ps.
function runner(m: Machine, a: Answers = {}) {
  // `caddy trust` makes an untrusted root trusted, as on a real machine.
  let trustRan = false;
  return scriptedRunner((c: CommandCall) => {
    if ([c.cmd, ...c.args].join(" ").includes("caddy trust")) trustRan = true;
    if (c.cmd === "diff") return processRunner(c.cmd, c.args, { capture: c.capture });
    if (c.cmd === "ps" && c.args[0] === "-axo" && (a.brewServices || a.caddy)) {
      return {
        stdout: `  1     0 root  /sbin/launchd\n  774  1 ${a.caddy?.user ?? "me"}  ${m.prefix}/opt/caddy/bin/caddy run --config ${m.caddyfile} --adapter caddyfile\n`,
      };
    }
    if (c.cmd === "brew" && c.args[1] === "info") {
      return { stdout: JSON.stringify([{ name: "caddy", pid: a.brewServices ? 774 : null }]) };
    }
    if (c.cmd === "openssl" && c.args[0] === "s_client")
      return servedWhileUp(a.served ?? servedNow(m));
    if (c.cmd === "security") return { status: a.trusted === false && !trustRan ? 1 : 0 };
    if (/(?:^|\/)tailscale$/i.test(c.cmd)) return MISSING;
    if (c.cmd === "caddy" && c.args[0] === "adapt") {
      return processRunner(c.cmd, c.args, { capture: c.capture });
    }
    return {};
  });
}

async function devsite(
  argv: string[],
  m: Machine,
  opts: {
    stdin?: string;
    terminal?: string | null;
    answers?: Answers;
    node?: false;
    settings?: object;
  } = {},
) {
  const cwd = makeRepo();
  if (opts.node !== false) await useNodeWith({ web: { folder: join(cwd, "apps", "web") } });
  const { runCommand, calls } = runner(m, opts.answers);
  let home: string | undefined;
  if (opts.settings !== undefined) {
    home = makeHome();
    writeSettings(home, opts.settings);
  }
  const r = await cli(argv, {
    cwd,
    home,
    caddyfile: m.caddyfile,
    runCommand,
    stdin: fakeStdin(opts.stdin ?? "", false),
    // init asks on the terminal; the other commands ask nothing.
    terminal:
      opts.terminal === null || argv[0] !== "init" ? null : fakeStdin(opts.terminal ?? "y", true),
  });
  const acted = calls
    .map((c) => [c.cmd, ...c.args].join(" "))
    .filter((c) => /^(brew services|caddy (trust|reload)|sudo)/.test(c));
  return { ...r, acted };
}

// --- ca export ---

test("ca export prints the CA root certificate and key, and writes no file", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: USER_CADDYFILE });
  writeFileSync(join(local(m), "root.key"), pki.rootKey);
  const before = snapshot(m.dir);
  const home = snapshot(m.home);
  const r = await devsite(["ca", "export"], m, { node: false });
  expect(r.stdout).toBe(`${pki.root.trimEnd()}\n${pki.rootKey.trimEnd()}\n`);
  expect(snapshot(m.dir)).toEqual(before);
  expect(snapshot(m.home)).toEqual(home);
  expect(r.status).toBe(0);
});

test("ca export with no CA root in Caddy's storage: exit 1, nothing on stdout @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: USER_CADDYFILE, root: null });
  const r = await devsite(["ca", "export"], m);
  expect(r.stdout).toBe("");
  expect(r.stderr).toContain(`Caddy's storage holds no CA root: ${join(local(m), "root.key")}`);
  expect(r.status).toBe(1);
});
