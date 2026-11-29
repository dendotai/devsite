// `devsite uninstall` scenarios: run(["uninstall"]) over the scratch Mac of the init and doctor scenarios, with devsite's own files in a scratch home and a scratch system root, a scripted runner, and a real node. Each test reads what uninstall printed, which commands it ran, and what is left on disk.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import type { CliContext } from "../src/context";
import { dnsmasqPaths } from "../src/dnsmasq";
import { installedProgram, nodePlistPath } from "../src/node/install";
import { nodeLog, settingsFile, stateFile, supportDir } from "../src/paths";
import { type CommandCall, cli, fakeStdin, makeIo, scriptedRunner } from "./helpers";
import { setUpMachine, useMachine, useNodeWith } from "./machine";

useMachine();

const UID = "501";

type Mac = {
  home: string;
  system: string;
  // What launchctl and security answer: which jobs are loaded, and whether the Keychain holds the secret.
  nodeLoaded: boolean;
  dnsmasqLoaded: boolean;
  secret: boolean;
};

// A Mac as init leaves it: the node's files in the home, devsite's dnsmasq files in the system root, the secret in the Keychain. Each part can be left out.
function devsiteMac(
  opts: { node?: boolean; dnsmasq?: boolean; secret?: boolean; dnsmasqLoaded?: boolean } = {},
): Mac {
  const { home, caddyfile } = setUpMachine();
  const system = mkdtempSync(join(tmpdir(), "devsite-system-"));
  const env = { DEVSITE_USER_HOME: home, DEVSITE_SYSTEM_ROOT: system };
  const { ctx } = makeIo({ caddyfile, home, env });
  if (opts.node !== false) {
    for (const f of [installedProgram(ctx), nodePlistPath(ctx), nodeLog(env), stateFile(env)]) {
      mkdirSync(dirname(f), { recursive: true });
      writeFileSync(f, "");
    }
    writeFileSync(settingsFile(env), "{}");
    writeFileSync(stateFile(env), "{}");
  }
  if (opts.dnsmasq !== false) {
    for (const f of Object.values(dnsmasqPaths(ctx))) {
      mkdirSync(dirname(f), { recursive: true });
      writeFileSync(f, "");
    }
  }
  return {
    home,
    system,
    nodeLoaded: opts.node !== false,
    dnsmasqLoaded: opts.dnsmasq !== false && opts.dnsmasqLoaded !== false,
    secret: opts.secret !== false,
  };
}

// launchctl bootout of the node stops the real node, as launchd's SIGTERM does; the sudo call removes the root files it names.
function runner(mac: Mac, node: { close: () => Promise<void> } | null) {
  return scriptedRunner((c: CommandCall) => {
    if (c.cmd === "launchctl" && c.args[0] === "print") {
      const loaded = c.args[1]?.startsWith("system/") ? mac.dnsmasqLoaded : mac.nodeLoaded;
      return { status: loaded ? 0 : 113 };
    }
    if (c.cmd === "launchctl" && c.args[0] === "bootout" && c.args[1]?.startsWith("gui/")) {
      mac.nodeLoaded = false;
      void node?.close();
      return {};
    }
    if (c.cmd === "security" && c.args[0] === "find-generic-password") {
      return { status: mac.secret ? 0 : 44 };
    }
    if (c.cmd === "security" && c.args[0] === "delete-generic-password") {
      mac.secret = false;
      return {};
    }
    if (c.cmd === "sudo") {
      rmSync(join(mac.system, "Library"), { recursive: true, force: true });
      return {};
    }
    return {};
  });
}

// heldPort: a node answers that is not the LaunchAgent's, so the bootout stops nothing.
async function uninstall(
  mac: Mac,
  opts: { stdin?: CliContext["stdin"]; node?: false; heldPort?: true } = {},
) {
  const node = opts.node === false ? null : await useNodeWith({ web: {} });
  const { runCommand, calls } = runner(mac, opts.heldPort ? null : node);
  const r = await cli(["uninstall"], {
    home: mac.home,
    runCommand,
    stdin: opts.stdin ?? fakeStdin("y", true),
    env: {
      DEVSITE_UID: UID,
      DEVSITE_SYSTEM_ROOT: mac.system,
      DEVSITE_NODE_WAIT_MS: opts.heldPort ? "300" : "2000",
    },
  });
  return { ...r, calls };
}

const line = (c: CommandCall) => [c.cmd, ...c.args].join(" ");
const sudoScript = (calls: CommandCall[]) => calls.find((c) => c.cmd === "sudo")?.args.at(-1);
const nodeAnswers = async () =>
  fetch(`${process.env.DEVSITE_NODE}/status`).then(
    () => true,
    () => false,
  );

test("uninstall prints its plan, and one y stops the node and removes devsite's own files", async () => {
  const mac = devsiteMac();
  const env = { DEVSITE_USER_HOME: mac.home };
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const plan = r.stdout.slice(0, r.stdout.indexOf("Remove devsite from this Mac?"));
  expect(plan).toContain("Step 1 of 4: stop the node and remove its LaunchAgent");
  expect(plan).toContain("Step 2 of 4: remove devsite's files in your home folder");
  expect(plan).toContain(
    "Step 3 of 4: stop devsite's dnsmasq and remove its LaunchDaemon and root files  [sudo]",
  );
  expect(plan).toContain("Step 4 of 4: delete the Tailscale OAuth client secret");
  expect(r.calls.map(line)).toContain(`launchctl bootout gui/${UID}/ai.den.devsite.node`);
  expect(await nodeAnswers()).toBe(false);
  expect(existsSync(supportDir(env))).toBe(false);
  expect(existsSync(dirname(nodeLog(env)))).toBe(false);
  expect(existsSync(join(mac.home, "Library", "LaunchAgents", "ai.den.devsite.node.plist"))).toBe(
    false,
  );
  expect(r.stdout).toContain("devsite's own files are removed from this Mac.");
});

test("uninstall stops devsite's dnsmasq and removes its root files in one sudo call", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac);
  expect(r.calls.filter((c) => c.cmd === "sudo")).toHaveLength(1);
  const script = sudoScript(r.calls) ?? "";
  const root = join(mac.system, "Library");
  expect(script).toContain("launchctl bootout system/ai.den.devsite.dnsmasq");
  expect(script).toContain(`rm -f ${join(root, "LaunchDaemons", "ai.den.devsite.dnsmasq.plist")}`);
  expect(script).toContain(`rm -rf '${join(root, "Application Support", "devsite")}'`);
  expect(script.indexOf("bootout")).toBeLessThan(script.indexOf("rm -f"));
});

test("uninstall removes the root files of a dnsmasq launchd has not loaded, with no bootout", async () => {
  const mac = devsiteMac({ dnsmasqLoaded: false });
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(sudoScript(r.calls)).not.toContain("bootout");
  expect(sudoScript(r.calls)).toContain("rm -f");
});

test("uninstall deletes the Tailscale secret as its last step, after the sudo call", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac);
  const commands = r.calls.map(line);
  const deleted = commands.indexOf(
    "security delete-generic-password -s devsite -a tailscale-oauth-client-secret",
  );
  expect(deleted).toBeGreaterThan(commands.findIndex((c) => c.startsWith("sudo ")));
  expect(r.calls.slice(deleted + 1).filter((c) => c.cmd !== "security")).toEqual([]);
  expect(mac.secret).toBe(false);
});

test("uninstall on a Mac with only the node's files runs no sudo", async () => {
  const mac = devsiteMac({ dnsmasq: false, secret: false });
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Step 2 of 2");
  expect(r.calls.some((c) => c.cmd === "sudo")).toBe(false);
  expect(r.calls.some((c) => c.args[0] === "delete-generic-password")).toBe(false);
});

test("uninstall on a Mac with nothing of devsite's says so and exits 0", async () => {
  const mac = devsiteMac({ node: false, dnsmasq: false, secret: false });
  const r = await uninstall(mac, { node: false });
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Nothing to remove: devsite has no files on this Mac.");
  expect(r.calls.some((c) => c.cmd === "sudo" || c.args[0] === "bootout")).toBe(false);
});

test("uninstall answered n changes nothing", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac, { stdin: fakeStdin("n", true) });
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("Stopped — nothing changed.");
  expect(r.calls.some((c) => c.cmd === "sudo" || c.args[0] === "bootout")).toBe(false);
  expect(existsSync(supportDir({ DEVSITE_USER_HOME: mac.home }))).toBe(true);
  expect(await nodeAnswers()).toBe(true);
});

test("uninstall with no terminal to ask on changes nothing and exits 1", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac, { stdin: fakeStdin("", false) });
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("cannot ask for confirmation; nothing changed");
  expect(existsSync(supportDir({ DEVSITE_USER_HOME: mac.home }))).toBe(true);
});

test("uninstall stops before it removes a file when another process holds the node's port", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac, { heldPort: true });
  expect(r.status).toBe(1);
  expect(r.stderr).toContain("is not the node's LaunchAgent");
  expect(existsSync(supportDir({ DEVSITE_USER_HOME: mac.home }))).toBe(true);
});
