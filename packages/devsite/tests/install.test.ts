// The install seam, the settings file, and a root Caddy, as init and doctor see them: run(argv) over a scratch Homebrew prefix, a scripted runner (ps, brew, openssl, security, sudo), and a local mock of Caddy's admin API.
import { expect, test } from "bun:test";
import { mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { processRunner } from "../src/context";
import {
  type CommandCall,
  fakeStdin,
  makeHome,
  makeIo,
  makeRepo,
  runAndRecordScenario,
  scriptedRunner,
  writeSettings,
} from "./helpers";
import {
  mockAdmin,
  nodeRoute,
  pki,
  servedWhileUp,
  setUpMachine,
  staleRoute,
  USER_CADDYFILE,
  useMachine,
  useNodeWith,
} from "./machine";

useMachine();

const SET_UP_CADDYFILE = USER_CADDYFILE;

type Answers = {
  // The `caddy run` line ps prints, without pid and ppid.
  caddy?: { user: string; args: string; pid?: number; ppid?: number };
  brewPrefix?: string | null;
  brewServicePid?: number;
  trusted?: boolean;
  // What the one sudo call brings up.
  onSudo?: () => void;
};

function runner(a: Answers = {}) {
  return scriptedRunner((c: CommandCall) => {
    if (c.cmd === "diff") return processRunner(c.cmd, c.args, { capture: c.capture });
    // ps shows the environment of the user's own processes only, so of a Caddy that runs as root, none.
    if (c.cmd === "ps" && c.args[0] === "-E") {
      const p = a.caddy;
      const home = process.env.DEVSITE_USER_HOME;
      return { stdout: p && p.user !== "root" ? `${p.args} HOME=${home}\n` : "" };
    }
    if (c.cmd === "ps") {
      const p = a.caddy;
      return {
        stdout: `  1     0 root  /sbin/launchd\n${p ? `  ${p.pid ?? 774}  ${p.ppid ?? 1} ${p.user}  ${p.args}\n` : ""}`,
      };
    }
    if (c.cmd === "brew" && c.args[0] === "--prefix") {
      return a.brewPrefix === null
        ? { status: 1 }
        : { stdout: `${a.brewPrefix ?? "/opt/homebrew"}\n` };
    }
    if (c.cmd === "brew" && c.args[1] === "info") {
      return {
        stdout: JSON.stringify([{ name: "caddy", pid: a.brewServicePid ?? null, log_path: null }]),
      };
    }
    if (c.cmd === "openssl") return servedWhileUp(pki.served);
    if (c.cmd === "security") return { status: a.trusted === false ? 1 : 0 };
    if (c.cmd === "caddy" && c.args[0] === "adapt") {
      return processRunner(c.cmd, c.args, { capture: c.capture });
    }
    if (c.cmd === "sudo") a.onSudo?.();
    return {};
  });
}

async function devsite(
  argv: string[],
  opts: {
    caddyfile?: string;
    answers?: Answers;
    settings?: object;
    noPrefixOverride?: boolean;
  } = {},
) {
  const { runCommand, calls } = runner(opts.answers);
  // Each run gets its own home, so a settings file of one run never reaches the next.
  const home = makeHome();
  process.env.DEVSITE_USER_HOME = home;
  if (opts.settings !== undefined) writeSettings(home, opts.settings);
  const cwd = makeRepo();
  await useNodeWith({ web: { folder: join(cwd, "apps", "web") } });
  const io = makeIo({
    cwd,
    caddyfile: opts.caddyfile,
    home,
    runCommand,
    stdin: fakeStdin("y", true),
  });
  if (opts.noPrefixOverride) delete io.ctx.env.DEVSITE_BREW_PREFIX;
  const status = await runAndRecordScenario(argv, io.ctx);
  const ran = calls.filter((c) => c.cmd !== "diff").map((c) => [c.cmd, ...c.args].join(" "));
  return {
    status,
    stdout: io.stdout.text(),
    stderr: io.stderr.text(),
    ran,
    sudo: ran.filter((c) => c.startsWith("sudo")),
    home,
  };
}

// --- the Homebrew prefix comes from `brew --prefix` ---

function expectPathsUnder(stdout: string, prefix: string) {
  expect(stdout).toContain(`Caddy: Homebrew at ${prefix}`);
  expect(stdout).toContain(`Caddy config: ${prefix}/etc/Caddyfile (Homebrew's default)`);
  expect(stdout).toContain(`devsite's Caddy config: ${prefix}/etc/devsite.d`);
  expect(stdout).toContain(`Caddy log: ${prefix}/var/log/caddy.log`);
}

// One test per prefix, each titled with its prefix as a literal: the scenario record reads a title from the source.
test("brew --prefix /opt/homebrew: doctor reads Caddy's paths under it @devsite-node", async () => {
  const brewPrefix = "/opt/homebrew";
  const r = await devsite(["doctor"], { noPrefixOverride: true, answers: { brewPrefix } });
  expect(r.ran).toContain("brew --prefix");
  expectPathsUnder(r.stdout, brewPrefix);
});

test("brew --prefix /usr/local: doctor reads Caddy's paths under it @devsite-node", async () => {
  const brewPrefix = "/usr/local";
  const r = await devsite(["doctor"], { noPrefixOverride: true, answers: { brewPrefix } });
  expect(r.ran).toContain("brew --prefix");
  expectPathsUnder(r.stdout, brewPrefix);
});

// --- a running Caddy keeps its config and its service manager ---

test("a running Caddy with another --config: init writes beside that config and reloads it @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const other = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const caddy = {
    user: "den",
    args: `${m.prefix}/opt/caddy/bin/caddy run --config ${other.caddyfile} --adapter caddyfile`,
  };
  const r = await devsite(["init"], {
    caddyfile: m.caddyfile,
    answers: { caddy, brewServicePid: 774 },
  });
  expect(r.ran).toContain(`caddy reload --config ${other.caddyfile} --adapter caddyfile`);
  expect(r.ran.filter((c) => c.startsWith("brew services start"))).toEqual([]);
  expect(readFileSync(join(other.dir, "devsite.d", "node.caddy"), "utf8")).toContain(
    "*.internal, *.localhost {",
  );
  expect(readFileSync(join(m.dir, "devsite.d", "node.caddy"), "utf8")).toContain(
    "*.internal, *.localhost {",
  );
  expect(r.status).toBe(0);

  const d = await devsite(["doctor"], {
    caddyfile: m.caddyfile,
    answers: { caddy, brewServicePid: 774 },
  });
  expect(d.stdout).toContain(`Caddy config: ${other.caddyfile} (the running Caddy's --config)`);
  expect(d.stdout).toContain("Service manager: brew services");
  expect(d.stdout).toContain("Runs as: you (the running Caddy)");
});

test("a Caddy run by hand in a terminal: doctor names the foreground process @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = setUpMachine();
  const caddy = { user: "den", args: `caddy run --config ${m.caddyfile}`, pid: 4242, ppid: 4000 };
  const r = await devsite(["doctor"], { caddyfile: m.caddyfile, answers: { caddy } });
  expect(r.stdout).toContain("Service manager: a foreground process (pid 4242)");
});

test("Caddy runs but its admin API does not answer: init does not start a second Caddy @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const caddy = {
    user: "den",
    args: `${m.prefix}/opt/caddy/bin/caddy run --config ${m.caddyfile}`,
  };
  const r = await devsite(["init"], { caddyfile: m.caddyfile, answers: { caddy } });
  expect(r.stdout).toContain("but Caddy runs (pid 774)");
  expect(r.stdout).toContain("fix: make Caddy's admin API listen on");
  expect(r.ran.filter((c) => c.startsWith("brew services start"))).toEqual([]);
  expect(r.status).toBe(0);
});

// --- a root Caddy ---

test("a root Caddy: write, reload, and trust run in exactly one sudo call @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const caddy = {
    user: "root",
    args: `${m.prefix}/opt/caddy/bin/caddy run --config ${m.caddyfile}`,
  };
  const routeFile = join(m.dir, "devsite.d", "node.caddy");
  const r = await devsite(["init"], { caddyfile: m.caddyfile, answers: { caddy, trusted: false } });
  expect(r.stdout).toContain(
    `Step 1 of 3: write 1 file in ${m.dir}, as the diff below shows  [sudo]`,
  );
  expect(r.stdout).toContain(
    "Step 2 of 3: load the Caddy config through Caddy's admin API  [sudo]",
  );
  expect(r.stdout).toContain("Step 3 of 3: trust Caddy's local CA  [sudo]");
  expect(r.sudo).toHaveLength(1);
  const script = r.sudo[0] as string;
  expect(script).toMatch(new RegExp(`cp \\S+devsite\\.next\\.\\S+ ${routeFile} && `));
  expect(script).toContain(
    `&& caddy reload --config ${m.caddyfile} --adapter caddyfile && caddy trust`,
  );
  // The files go into place only through sudo.
  expect(readFileSync(routeFile, "utf8")).toStartWith("# an older devsite\n");
  expect(r.ran.filter((c) => c.startsWith("caddy ") && !c.startsWith("caddy adapt "))).toEqual([]);
  expect(r.status).toBe(0);
});

test("caddy.user root with Caddy stopped: start, wait for the admin API, and trust in one sudo call @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE, root: null });
  const answers: Answers = {};
  // The sudo call starts Caddy as root, which makes its CA in the pinned storage.
  answers.onSudo = () => {
    answers.caddy = {
      user: "root",
      args: `${m.prefix}/opt/caddy/bin/caddy run --config ${m.caddyfile}`,
    };
    answers.brewServicePid = 774;
    mkdirSync(join(m.storage, "pki", "authorities", "local"), { recursive: true });
    writeFileSync(join(m.storage, "pki", "authorities", "local", "root.crt"), pki.root);
    void mockAdmin([nodeRoute()]);
  };
  const r = await devsite(["init"], {
    caddyfile: m.caddyfile,
    answers,
    settings: { caddy: { user: "root" } },
  });
  expect(r.stdout).toContain("start Caddy as root  [sudo]");
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain("✓ Caddy's admin API answers");
  expect(after).toContain(
    `✓ that CA is trusted in the keychain — ${join(m.storage, "pki", "authorities", "local", "root.crt")}`,
  );
  expect(r.sudo).toHaveLength(1);
  expect(r.sudo[0]).toContain('If you run Caddy another way, set caddy.run to "manual" in ');
  expect(r.sudo[0]).toContain("sh -c brew services start caddy && sh -c 'i=0; until curl");
  expect(r.sudo[0]).toContain("&& caddy trust");
  // The shell loop runs inside the sudo call; the step list names what it waits for.
  expect(r.stdout).toContain("  wait up to 5 s for Caddy's admin API\n");
  expect(r.stdout).not.toContain("sudo sh -c 'i=0");
  expect(r.status).toBe(0);
});

// --- an install devsite does not know ---

test("Caddy from outside Homebrew with --config: init writes beside that config and reloads it @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const caddy = { user: "den", args: `/usr/local/bin/caddy run --config ${m.caddyfile}` };
  const r = await devsite(["init"], { caddyfile: m.caddyfile, answers: { caddy } });
  expect(r.stdout).toContain("✓ Caddy is installed — an install devsite does not know");
  expect(r.ran).toContain(`caddy reload --config ${m.caddyfile} --adapter caddyfile`);
  expect(readFileSync(join(m.dir, "devsite.d", "node.caddy"), "utf8")).toContain(
    "*.internal, *.localhost {",
  );
  expect(r.status).toBe(0);
});

test("Caddy from outside Homebrew at /etc/caddy: doctor reads its config from the running Caddy's --config @devsite-node", async () => {
  const caddy = { user: "den", args: "/usr/local/bin/caddy run --config /etc/caddy/Caddyfile" };
  const d = await devsite(["doctor"], { answers: { caddy } });
  expect(d.stdout).toContain("Caddy: an install devsite does not know");
  expect(d.stdout).toContain("Caddy config: /etc/caddy/Caddyfile (the running Caddy's --config)");
  expect(d.stdout).toContain("devsite's Caddy config: /etc/caddy/devsite.d");
  expect(d.stdout).not.toContain("devsite knows this machine's Caddy install");
});

test("Caddy from outside Homebrew with no --config: init stops and names caddy.config, doctor reports the same @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const caddy = { user: "den", args: "/usr/local/bin/caddy run" };
  const r = await devsite(["init"], { caddyfile: m.caddyfile, answers: { caddy } });
  expect(r.stderr).toContain(
    "This machine's Caddy is an install devsite does not know: Caddy runs from /usr/local/bin/caddy, which is not Homebrew's Caddy, with no --config.",
  );
  expect(r.stderr).toContain(
    `set caddy.config to the path of your main Caddy config in ${join(r.home, "Library", "Application Support", "devsite", "config.json")}`,
  );
  expect(r.status).toBe(1);

  const d = await devsite(["doctor"], { caddyfile: m.caddyfile, answers: { caddy } });
  expect(d.stdout).toContain(
    "✗ devsite knows this machine's Caddy install — Caddy runs from /usr/local/bin/caddy",
  );
  expect(d.stdout).toContain("fix: set caddy.config to the path of your main Caddy config in");
  expect(d.status).toBe(1);
});

test("a caddy put under the Homebrew prefix by hand: not Homebrew's, so init stops @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE, installed: false });
  mkdirSync(join(m.prefix, "bin"));
  writeFileSync(join(m.prefix, "bin", "caddy"), "");
  const caddy = { user: "den", args: `${m.prefix}/bin/caddy run` };
  const r = await devsite(["init"], { caddyfile: m.caddyfile, answers: { caddy } });
  expect(r.stderr).toContain(
    `Caddy runs from ${m.prefix}/bin/caddy, which is not Homebrew's Caddy`,
  );
  expect(r.status).toBe(1);
});

test("no Homebrew: init stops and names caddy.config @devsite-node", async () => {
  const r = await devsite(["init"], { noPrefixOverride: true, answers: { brewPrefix: null } });
  expect(r.stderr).toContain(
    "This machine's Caddy is an install devsite does not know: Homebrew is not on this machine.",
  );
  expect(r.stderr).toContain("set caddy.config");
  expect(r.status).toBe(1);
});

// --- each setting on ---

test("caddy.config gets an unknown install past the stop: init writes beside that config @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const caddy = { user: "den", args: "/usr/local/bin/caddy run --config /somewhere/else" };
  const r = await devsite(["init"], {
    caddyfile: m.caddyfile,
    answers: { caddy },
    settings: { caddy: { config: m.caddyfile } },
  });
  expect(r.stdout).toContain(`✓ Caddy is installed — an install devsite does not know`);
  expect(r.ran).toContain(`caddy reload --config ${m.caddyfile} --adapter caddyfile`);
  expect(readFileSync(join(m.dir, "devsite.d", "node.caddy"), "utf8")).toContain(
    "*.internal, *.localhost {",
  );
  expect(r.status).toBe(0);
});

test("caddy.user root over a Caddy that runs as the user: init writes and reloads with sudo @devsite-node", async () => {
  await mockAdmin([nodeRoute()]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const caddy = {
    user: "den",
    args: `${m.prefix}/opt/caddy/bin/caddy run --config ${m.caddyfile}`,
  };
  const r = await devsite(["init"], {
    caddyfile: m.caddyfile,
    answers: { caddy },
    settings: { caddy: { user: "root" } },
  });
  expect(r.sudo).toHaveLength(1);
  expect(r.sudo[0]).toContain(`caddy reload --config ${m.caddyfile}`);
  expect(r.status).toBe(0);
  const d = await devsite(["doctor"], {
    caddyfile: m.caddyfile,
    answers: { caddy },
    settings: { caddy: { user: "root" } },
  });
  expect(d.stdout).toContain("Runs as: root (the caddy.user setting)");
});

test("caddy.run manual: init writes the files, does not reload, and prints the reload command @devsite-node", async () => {
  const runtime = { match: [{ host: ["api.example.internal"] }], handle: [], terminal: true };
  await mockAdmin([nodeRoute(), runtime]);
  const m = staleRoute(setUpMachine({ caddyfile: SET_UP_CADDYFILE }));
  const r = await devsite(["init"], {
    caddyfile: m.caddyfile,
    settings: { caddy: { run: "manual" } },
  });
  expect(r.stdout).toContain(
    "Step 2 of 2: reload Caddy yourself, so it reads the files written above",
  );
  expect(r.stdout).toContain(
    "caddy.run is manual in your devsite settings, so init does not reload it",
  );
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain(
    "– Caddy has devsite's route for *.internal and *.localhost — waits on step 2 below",
  );
  expect(after).not.toContain("✓ Caddy has devsite's route");
  const next = after.slice(after.indexOf("\nNext steps\n"));
  expect(next).toStartWith(
    "\nNext steps\n  Step 2 of 2: reload Caddy yourself, so it reads the files written above\n",
  );
  expect(next.indexOf("drops the route for api.example.internal")).toBeGreaterThan(0);
  expect(next.indexOf("drops the route for api.example.internal")).toBeLessThan(
    next.indexOf(`\n     caddy reload --config ${m.caddyfile} --adapter caddyfile\n`),
  );
  expect(r.stdout).not.toContain("\nStep 2 of 2:");
  expect(r.stdout).not.toContain("From now on");
  expect(r.ran.filter((c) => c.startsWith("caddy ") && !c.startsWith("caddy adapt "))).toEqual([]);
  expect(readFileSync(join(m.dir, "devsite.d", "node.caddy"), "utf8")).toContain(
    "*.internal, *.localhost {",
  );
  expect(r.status).toBe(0);
});

test("a settings file devsite cannot use stops init and doctor, naming the setting @devsite-node", async () => {
  for (const argv of [["init"], ["doctor"]]) {
    const r = await devsite(argv, { settings: { caddy: { user: "admin" } } });
    expect(r.stderr).toContain('caddy.user must be "user" or "root", not "admin"');
    expect(r.status).toBe(1);
  }
  const r = await devsite(["doctor"], { settings: { caddy: { reloads: "manual" } } });
  expect(r.stderr).toContain("unknown setting caddy.reloads");
  expect(r.status).toBe(1);
});

test("the old caddy.reload key stops init and doctor with the known keys @devsite-node", async () => {
  for (const argv of [["init"], ["doctor"]]) {
    const r = await devsite(argv, { settings: { caddy: { reload: "manual" } } });
    expect(r.stderr).toContain(
      "unknown setting caddy.reload (known: caddy.config, caddy.user, caddy.run, dnsmasq.run)",
    );
    expect(r.status).toBe(1);
  }
});

test("caddy.run manual and a stopped Homebrew Caddy: init runs no brew services, hands the start to you, and fails; doctor names the setting @devsite-node", async () => {
  const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
  const settings = { caddy: { run: "manual" } };
  const r = await devsite(["init"], { caddyfile: m.caddyfile, settings });
  expect(r.ran.filter((c) => c.startsWith("brew services"))).toEqual([]);
  expect(r.stdout).toContain("start Caddy yourself, so it reads devsite's files");
  expect(r.stdout).not.toContain("Apply these changes?");
  expect(r.stdout).toContain(
    "caddy.run is manual in your devsite settings, so init does not start it",
  );
  expect(r.stdout).not.toContain("\nStep 1 of 1:");
  const after = r.stdout.slice(r.stdout.indexOf("Checks after this run"));
  expect(after).toContain("✗ Caddy's admin API answers — no answer\n      fix: do step 1 below\n");
  expect(after).toContain(
    "\nNext steps\n  Step 1 of 1: start Caddy yourself, so it reads devsite's files\n",
  );
  expect(after).toContain("\n     make Caddy's admin API answer on http://127.0.0.1:");
  expect(r.status).toBe(1);

  const d = await devsite(["doctor"], { caddyfile: m.caddyfile, settings });
  expect(d.stdout).toMatch(
    /fix: start Caddy the way you run it, with its admin API on http:\/\/127\.0\.0\.1:\d+; caddy\.run is manual in your devsite settings, so init does not start Caddy\n/,
  );
  expect(d.stdout).not.toContain("fix: run `bunx devsite init`\n");
  expect(d.status).toBe(1);
});

test(
  "brew services start leaves Caddy down: init stops and names brew services restart @devsite-node",
  async () => {
    const m = setUpMachine({ caddyfile: SET_UP_CADDYFILE });
    const r = await devsite(["init"], { caddyfile: m.caddyfile });
    expect(r.ran).toContain("brew services start caddy");
    expect(r.stderr).toContain("the Caddy service did not start within 5 s. See ");
    expect(r.stderr).toContain(
      "run `brew services restart caddy`, then `bunx devsite init` again.\n",
    );
    expect(r.stderr).toContain('If you run Caddy another way, set caddy.run to "manual" in ');
    expect(r.status).toBe(1);
  },
  { timeout: 10_000 },
);
