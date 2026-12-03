// `devsite uninstall` scenarios: run(["uninstall"]) over the scratch Mac of the init and doctor scenarios, with devsite's own files in a scratch home and a scratch system root, devsite's Caddy config in a scratch Homebrew prefix, a scripted runner, the local mock of Caddy's admin API, and a real node. Each test reads what uninstall printed, which commands it ran, and what is left on disk.
import { expect, setDefaultTimeout, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { type CliContext, processRunner } from "../src/context";
import { launchAgentPlist, launchAgentProgramDir } from "../src/devsite-app";
import { dnsmasqPaths } from "../src/dnsmasq";
import { nodeLog, settingsFile, stateFile, supportDir } from "../src/paths";
import { TRUST_CREDENTIALS_URL } from "../src/tailscale";
import {
  type CommandCall,
  cli,
  fakeStdin,
  makeIo,
  STORED_SECRET_ATTRS,
  scriptedRunner,
  writeSettings,
} from "./helpers";
import {
  adminConfig,
  adminWrites,
  loadAdminConfig,
  type Machine,
  mockAdmin,
  setUpMachine,
  useMachine,
  useNodeWith,
} from "./machine";
import { useNodes } from "./node-helpers";
import { fakeSplitDnsApi, type Route, SECRET } from "./split-dns-api";

type FakeApi = ReturnType<typeof fakeSplitDnsApi>;

import { OTHER_MAC, THIS_MAC, twoMacs } from "./two-macs";

useMachine();
useNodes();
// The split DNS route tests start two real nodes, as the takeover tests do.
setDefaultTimeout(15_000);

const UID = "501";

type Mac = {
  home: string;
  system: string;
  caddy: Machine;
  // What launchctl and security answer: which jobs are loaded, and whether the Keychain holds the secret.
  nodeLoaded: boolean;
  dnsmasqLoaded: boolean;
  secret: boolean;
  // The secret was stored before devsite.app stored it (#180), so `security` reads it.
  oldSecret?: boolean;
  // Whether `security verify-cert` finds Caddy's CA root trusted.
  trusted: boolean;
  // Whether `brew services info caddy` reports the service loaded.
  brewService: boolean;
  // The `caddy run` line ps prints; null: no Caddy runs.
  running: { user: string; args: string } | null;
};

// A Mac as init leaves it: the node's files in the home, devsite's dnsmasq files in the system root, the secret in the Keychain, and devsite's Caddyfile lines and devsite.d (or the Caddy dir `caddy` sets up). Each part can be left out.
function devsiteMac(
  opts: {
    node?: boolean;
    dnsmasq?: boolean;
    secret?: boolean;
    dnsmasqLoaded?: boolean;
    caddy?: Parameters<typeof setUpMachine>[0];
    settings?: object;
  } = {},
): Mac {
  const caddy = setUpMachine(opts.caddy);
  const { home, caddyfile } = caddy;
  const system = mkdtempSync(join(tmpdir(), "devsite-system-"));
  const env = { DEVSITE_USER_HOME: home, DEVSITE_SYSTEM_ROOT: system };
  const { ctx } = makeIo({ caddyfile, home, env, app: opts.node !== false });
  if (opts.node !== false) {
    // A Mac moved off devsite 2.0's LaunchAgent before init ran again keeps its old files too.
    const program = join(launchAgentProgramDir(ctx), "cli.js");
    for (const f of [program, launchAgentPlist(ctx), nodeLog(env), stateFile(env)]) {
      mkdirSync(dirname(f), { recursive: true });
      writeFileSync(f, "");
    }
    writeFileSync(settingsFile(env), "{}");
    writeFileSync(stateFile(env), "{}");
  }
  if (opts.settings !== undefined) writeSettings(home, opts.settings);
  if (opts.dnsmasq !== false) {
    for (const f of Object.values(dnsmasqPaths(ctx))) {
      mkdirSync(dirname(f), { recursive: true });
      writeFileSync(f, "");
    }
  }
  return {
    home,
    system,
    caddy,
    nodeLoaded: opts.node !== false,
    dnsmasqLoaded: opts.dnsmasq !== false && opts.dnsmasqLoaded !== false,
    secret: opts.secret !== false,
    trusted: false,
    brewService: false,
    running: null,
  };
}

// A Mac with nothing of devsite's left: Homebrew's Caddy with an empty Caddyfile.
const bareMac = () =>
  devsiteMac({
    node: false,
    dnsmasq: false,
    secret: false,
    caddy: { caddyfile: "", devsiteFiles: false },
  });

// Homebrew's Caddy runs, as `user`, with `config` as its --config; null config: with none, so its config came through the admin API.
function caddyRuns(mac: Mac, user = "den", config: string | null = mac.caddy.caddyfile) {
  const flag = config === null ? "" : ` --config ${config}`;
  mac.running = { user, args: `${mac.caddy.prefix}/opt/caddy/bin/caddy run${flag}` };
}

// launchctl bootout of the node stops the real node, as launchd's SIGTERM does; the sudo call removes the root files it names. A reload of a JSON file loads it as Caddy's live config. devsite.app's route commands act on the fake API's state, as the binary acts on Tailscale's API.
function runner(mac: Mac, node: { stop: () => Promise<void> } | null, api: FakeApi) {
  return scriptedRunner((c: CommandCall) => {
    if (c.cmd.endsWith("/devsite.app/Contents/MacOS/devsite") && c.args[0]?.endsWith("-route")) {
      if (api.state.down) return { status: 1 };
      if (c.args[0] === "read-route") {
        api.state.reads += 1;
        return { stdout: (api.state.route ?? []).map((n) => `${n}\n`).join("") };
      }
      api.state.route = null;
      api.state.clears += 1;
      return {};
    }
    if (c.cmd === "diff") return processRunner(c.cmd, c.args, { capture: c.capture });
    if (c.cmd === "ps") {
      return { stdout: mac.running ? `  774  1 ${mac.running.user}  ${mac.running.args}\n` : "" };
    }
    if (c.cmd === "caddy" && c.args[0] === "reload" && !c.args.includes("--adapter")) {
      loadAdminConfig(JSON.parse(readFileSync(c.args[2] as string, "utf8")));
      return {};
    }
    if (c.cmd === "launchctl" && c.args[0] === "print") {
      const loaded = c.args[1]?.startsWith("system/") ? mac.dnsmasqLoaded : mac.nodeLoaded;
      return { status: loaded ? 0 : 113 };
    }
    if (c.cmd === "open" && c.args.at(-1) === "unregister") {
      mac.nodeLoaded = false;
      void node?.stop();
      return {};
    }
    if (c.cmd === "security" && c.args[0] === "find-generic-password") {
      if (!mac.secret) return { status: 44 };
      if (c.args.includes("-w")) return { stdout: `${SECRET}\n` };
      return { stdout: mac.oldSecret ? "" : STORED_SECRET_ATTRS };
    }
    if (c.cmd === "security" && c.args[0] === "verify-cert") {
      return { status: mac.trusted ? 0 : 1 };
    }
    if (c.cmd === "brew" && c.args.join(" ") === "services info caddy --json") {
      return { stdout: JSON.stringify([{ name: "caddy", loaded: mac.brewService }]) };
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

// heldPort: a node answers that is not the LaunchAgent's, so the bootout stops nothing. node: a node the test started, which the bootout stops. api: the fake of Tailscale's API; by default a fake with no route, so no test calls the real API. The default keys answer y to the plan of devsite's own files and y to the Caddy question, then Enter to every question after it.
async function uninstall(
  mac: Mac,
  opts: {
    stdin?: CliContext["stdin"];
    node?: false | { stop: () => Promise<void> };
    heldPort?: true;
    api?: FakeApi;
  } = {},
) {
  const node =
    opts.node === false
      ? null
      : opts.node !== undefined
        ? opts.node
        : await useNodeWith({ web: {} });
  const api = opts.api ?? fakeSplitDnsApi(null);
  const { runCommand, calls } = runner(mac, opts.heldPort ? null : node, api);
  const r = await cli(["uninstall"], {
    app: false,
    caddyfile: mac.caddy.caddyfile,
    home: mac.home,
    runCommand,
    stdin: opts.stdin ?? fakeStdin(["y", "y", ...ENTERS], true),
    env: {
      DEVSITE_UID: UID,
      DEVSITE_SYSTEM_ROOT: mac.system,
      DEVSITE_NODE_WAIT_MS: opts.heldPort ? "300" : "2000",
      DEVSITE_TAILSCALE_API: api.url,
    },
  });
  return { ...r, calls };
}

const line = (c: CommandCall) => [c.cmd, ...c.args].join(" ");
const sudoScripts = (calls: CommandCall[]) =>
  calls.filter((c) => c.cmd === "sudo").map((c) => c.args.at(-1) ?? "");
const sudoScript = (calls: CommandCall[]) => sudoScripts(calls)[0];
const nodeAnswers = async () =>
  fetch(`${process.env.DEVSITE_NODE}/status`).then(
    () => true,
    () => false,
  );
const CADDY_QUESTION = "Remove devsite's part of your Caddy config? [Y/n]";
// Enter takes each question's default.
const ENTERS = ["\r", "\r", "\r", "\r", "\r"];

test("uninstall prints its plan, and one y stops the node and removes devsite's own files", async () => {
  const mac = devsiteMac();
  const env = { DEVSITE_USER_HOME: mac.home };
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const plan = r.stdout.slice(0, r.stdout.indexOf("Remove devsite from this Mac?"));
  expect(plan).toContain("Step 1 of 4: stop the node, unregister it, and remove devsite.app");
  expect(plan).toContain("Step 2 of 4: remove devsite's files in your home folder");
  expect(plan).toContain(
    "Step 3 of 4: stop devsite's dnsmasq and remove its LaunchDaemon and root files  [sudo]",
  );
  expect(plan).toContain("Step 4 of 4: delete the Tailscale OAuth client secret");
  const app = join(mac.system, "Applications", "devsite.app");
  expect(r.calls.map(line)).toContain(`open -W -a ${app} --args unregister`);
  expect(await nodeAnswers()).toBe(false);
  expect(existsSync(app)).toBe(false);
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
  // The diff after it belongs to the Caddy question, which follows devsite's own files.
  const after = r.calls.slice(deleted + 1).filter((c) => !["security", "diff"].includes(c.cmd));
  expect(after).toEqual([]);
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

test("uninstall on a Mac with nothing of devsite's and nothing to ask about says so and exits 0", async () => {
  const mac = devsiteMac({
    node: false,
    dnsmasq: false,
    secret: false,
    caddy: { caddyfile: "", devsiteFiles: false, installed: false },
  });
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
  expect(caddyText(mac)).toContain("import devsite.d/*.caddy # devsite");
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
  expect(r.stderr).toContain("and devsite.app did not start it");
  expect(existsSync(supportDir({ DEVSITE_USER_HOME: mac.home }))).toBe(true);
});

// --- devsite's Caddy config ---

const devsiteDir = (mac: Mac) => join(mac.caddy.dir, "devsite.d");
const caddyText = (mac: Mac) => readFileSync(mac.caddy.caddyfile, "utf8");
const afterOwnFiles = (stdout: string) =>
  stdout.slice(stdout.indexOf("devsite's own files are removed from this Mac."));

test("uninstall shows the diff of devsite's Caddyfile lines, and a y deletes them and devsite.d, then reloads Caddy", async () => {
  const mac = devsiteMac();
  caddyRuns(mac);
  const before = caddyText(mac);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const caddyPart = afterOwnFiles(r.stdout);
  const plan = caddyPart.slice(0, caddyPart.indexOf(CADDY_QUESTION));
  expect(plan).toContain("-import devsite.d/*.caddy # devsite");
  expect(plan).toContain("-\ton_demand_tls {");
  expect(plan).toContain("-\tstorage file_system {");
  expect(plan).toContain(devsiteDir(mac));
  expect(caddyText(mac)).toBe("");
  expect(existsSync(devsiteDir(mac))).toBe(false);
  expect(readFileSync(`${mac.caddy.caddyfile}.bak`, "utf8")).toBe(before);
  expect(r.calls.map(line)).toContain(
    `caddy reload --config ${mac.caddy.caddyfile} --adapter caddyfile`,
  );
});

test("uninstall deletes only devsite's lines from a Caddyfile of the user's own", async () => {
  const mac = devsiteMac({
    caddy: {
      caddyfile: [
        "{",
        "\temail dev@example.com",
        "\tstorage file_system {",
        '\t\troot "STORAGE"',
        "\t}",
        "\t# devsite: Caddy asks the devsite node before it signs a certificate for a name.",
        "\ton_demand_tls {",
        "\t\task http://127.0.0.1:47380/tls-allowed",
        "\t}",
        "}",
        "",
        "import devsite.d/*.caddy # devsite",
        "",
        "app.localhost {",
        "\timport devsite-guard",
        "\treverse_proxy localhost:3000",
        "}",
        "",
      ].join("\n"),
    },
  });
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(caddyText(mac)).toBe(
    [
      "{",
      "\temail dev@example.com",
      "\tstorage file_system {",
      `\t\troot "${mac.caddy.storage}"`,
      "\t}",
      "}",
      "",
      "app.localhost {",
      "\treverse_proxy localhost:3000",
      "}",
      "",
    ].join("\n"),
  );
});

test("uninstall deletes devsite's storage pin from the user's global options block, and an ask of the user's own stays", async () => {
  const mac = devsiteMac({
    caddy: {
      caddyfile: [
        "{",
        "\temail dev@example.com",
        "\ton_demand_tls {",
        "\t\task http://127.0.0.1:9000/mine",
        "\t}",
        "\t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs",
        "\t# it (the always-on service vs a foreground process). Every device trusts",
        "\t# this one CA root: STORAGE/pki/authorities/local/root.crt",
        "\tstorage file_system {",
        '\t\troot "STORAGE"',
        "\t}",
        "}",
        "",
        "import devsite.d/*.caddy # devsite",
        "",
      ].join("\n"),
    },
  });
  await uninstall(mac);
  expect(caddyText(mac)).toBe(
    [
      "{",
      "\temail dev@example.com",
      "\ton_demand_tls {",
      "\t\task http://127.0.0.1:9000/mine",
      "\t}",
      "}",
      "",
    ].join("\n"),
  );
});

test("uninstall never restores Caddyfile.pre-devsite, and its closing message names it", async () => {
  const mac = devsiteMac();
  const first = `${mac.caddy.caddyfile}.pre-devsite`;
  writeFileSync(first, "{\n\tdefault_bind 127.0.0.1\n}\n");
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(readFileSync(first, "utf8")).toBe("{\n\tdefault_bind 127.0.0.1\n}\n");
  expect(caddyText(mac)).toBe("");
  const closing = r.stdout.slice(r.stdout.indexOf(CADDY_QUESTION));
  expect(closing).toContain(first);
  expect(closing).toContain("default_bind");
});

test("uninstall answered n at the Caddy question keeps the Caddy config, and the rest still runs", async () => {
  const mac = devsiteMac();
  caddyRuns(mac);
  const before = caddyText(mac);
  const r = await uninstall(mac, { stdin: fakeStdin(["y", "n", ...ENTERS], true) });
  expect(r.status).toBe(0);
  expect(caddyText(mac)).toBe(before);
  expect(existsSync(devsiteDir(mac))).toBe(true);
  expect(r.calls.some((c) => c.cmd === "caddy")).toBe(false);
  expect(existsSync(supportDir({ DEVSITE_USER_HOME: mac.home }))).toBe(false);
  expect(mac.secret).toBe(false);
  expect(r.stdout.slice(r.stdout.indexOf(CADDY_QUESTION))).toContain(
    "Your Caddy config stays as it is.",
  );
});

test("uninstall on a Mac with only devsite's Caddy config asks only the Caddy question", async () => {
  const mac = devsiteMac({ node: false, dnsmasq: false, secret: false });
  const r = await uninstall(mac, { node: false, stdin: fakeStdin(["y", ...ENTERS], true) });
  expect(r.status).toBe(0);
  expect(r.stdout).not.toContain("Remove devsite from this Mac?");
  expect(r.stdout).toContain(CADDY_QUESTION);
  expect(caddyText(mac)).toBe("");
  expect(existsSync(devsiteDir(mac))).toBe(false);
});

test("uninstall runs the Caddy steps of a root Caddy in one sudo call, the way init does", async () => {
  const mac = devsiteMac({ dnsmasq: false });
  caddyRuns(mac, "root");
  const before = caddyText(mac);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const scripts = sudoScripts(r.calls);
  expect(scripts).toHaveLength(1);
  const script = scripts[0] ?? "";
  const { caddyfile } = mac.caddy;
  expect(script).toContain(`cp ${caddyfile} ${caddyfile}.bak`);
  expect(script).toMatch(new RegExp(`cp \\S+ ${caddyfile}( |$)`));
  expect(script).toContain(`rm -rf ${devsiteDir(mac)}`);
  expect(script).toContain(`caddy reload --config ${caddyfile} --adapter caddyfile`);
  expect(script.indexOf("rm -rf")).toBeLessThan(script.indexOf("caddy reload"));
  // The scripted sudo runs nothing, so the root-owned files stay as they were.
  expect(caddyText(mac)).toBe(before);
});

// devsite's objects as init tags them, beside objects of the user's own; the objects' content does not matter to uninstall.
const tagged = (id: string) => ({ "@id": id, handle: [{ handler: "static_response" }] });
const USER_ROUTE = { match: [{ host: ["app.localhost"] }], handle: [{ handler: "file_server" }] };
const USER_POLICY = { subjects: ["app.localhost"], issuers: [{ module: "internal" }] };
const jsonConfig = () => ({
  apps: {
    http: {
      servers: {
        srv0: {
          listen: [":443"],
          routes: [tagged("devsite.node.srv0"), USER_ROUTE],
          errors: { routes: [tagged("devsite.errors.srv0")] },
        },
      },
    },
    tls: {
      automation: {
        policies: [{ "@id": "devsite.tls", on_demand: true }, USER_POLICY],
        on_demand: { "@id": "devsite.ask", permission: { module: "http" } },
      },
    },
  },
});
const devsiteTags = (config: unknown) => JSON.stringify(config).match(/"devsite\.[^"]*"/g) ?? [];

test("uninstall deletes the devsite.* objects from a JSON config file, after a diff and a y, then reloads it", async () => {
  const mac = devsiteMac({ caddy: { devsiteFiles: false, caddyfile: "" } });
  const json = join(mac.caddy.dir, "caddy.json");
  writeFileSync(json, `${JSON.stringify(jsonConfig(), null, "\t")}\n`);
  await mockAdmin([], { config: jsonConfig() });
  caddyRuns(mac, "den", json);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const plan = afterOwnFiles(r.stdout);
  expect(plan.slice(0, plan.indexOf(CADDY_QUESTION))).toMatch(
    /^-\s+"@id": "devsite\.node\.srv0",$/m,
  );
  const left = JSON.parse(readFileSync(json, "utf8"));
  expect(devsiteTags(left)).toEqual([]);
  expect(left.apps.http.servers.srv0.routes).toEqual([USER_ROUTE]);
  expect(left.apps.tls.automation.policies).toEqual([USER_POLICY]);
  expect(readFileSync(json, "utf8")).toStartWith('{\n\t"apps"');
  expect(r.calls.map(line)).toContain(`caddy reload --config ${json}`);
  expect(devsiteTags(adminConfig())).toEqual([]);
});

test("uninstall deletes the devsite.* objects from a live config with no file through Caddy's admin API", async () => {
  const mac = devsiteMac({ caddy: { devsiteFiles: false, caddyfile: "" } });
  const live = jsonConfig();
  Object.assign(live.apps.http.servers, {
    devsite: {
      listen: [":8443"],
      routes: [tagged("devsite.node.devsite")],
      errors: { routes: [tagged("devsite.errors.devsite")] },
    },
  });
  await mockAdmin([], { config: live });
  caddyRuns(mac, "den", null);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const plan = afterOwnFiles(r.stdout).slice(0, afterOwnFiles(r.stdout).indexOf(CADDY_QUESTION));
  expect(plan).toContain("deletes devsite's route in server srv0 (devsite.node.srv0)");
  expect(plan).toContain("deletes the server devsite, which init added");
  expect(adminWrites.every((w) => w.method === "DELETE")).toBe(true);
  const after = adminConfig() as ReturnType<typeof jsonConfig>;
  expect(devsiteTags(after)).toEqual([]);
  expect(Object.keys(after.apps.http.servers)).toEqual(["srv0"]);
  expect(after.apps.http.servers.srv0.routes).toEqual([USER_ROUTE]);
  expect(r.calls.some((c) => c.cmd === "caddy")).toBe(false);
});

test("uninstall deletes an `import devsite-guard` line with a comment, as init counts it as guarded", async () => {
  const mac = devsiteMac({
    caddy: {
      caddyfile:
        "import devsite.d/*.caddy # devsite\n\napp.localhost {\n\timport devsite-guard # LAN\n\trespond ok\n}\n",
    },
  });
  await uninstall(mac);
  expect(caddyText(mac)).toBe("app.localhost {\n\trespond ok\n}\n");
});

test("uninstall keeps a storage line that Caddyfile.pre-devsite shows was the user's, and deletes only devsite's comment above it", async () => {
  const mac = devsiteMac();
  writeFileSync(
    `${mac.caddy.caddyfile}.pre-devsite`,
    `{\n\tstorage file_system {\n\t\troot "${mac.caddy.storage}"\n\t}\n}\n`,
  );
  await uninstall(mac);
  expect(caddyText(mac)).toBe(
    `{\n\tstorage file_system {\n\t\troot "${mac.caddy.storage}"\n\t}\n}\n`,
  );
});

test("uninstall says it cannot read a live config whose admin API does not answer, and exits 1 when nothing else is left", async () => {
  const mac = devsiteMac({
    node: false,
    dnsmasq: false,
    secret: false,
    caddy: { devsiteFiles: false, caddyfile: "" },
  });
  process.env.DEVSITE_CADDY_ADMIN = "http://127.0.0.1:9";
  caddyRuns(mac, "den", null);
  const r = await uninstall(mac, { node: false, stdin: fakeStdin(ENTERS, true) });
  expect(r.status).toBe(1);
  expect(r.stdout).not.toContain("Nothing to remove");
  expect(r.stderr).toContain("Caddy's admin API at http://127.0.0.1:9 does not answer");
  expect(r.stderr).toContain("uninstall leaves your Caddy config as it is.");
});

test("uninstall asks nothing about Caddy's Homebrew service when caddy.run is manual", async () => {
  const mac = devsiteMac({ settings: { caddy: { run: "manual" } } });
  withBrew(mac);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(r.stdout).not.toContain(BREW_QUESTIONS[0]);
  expect(r.stdout).toContain(BREW_QUESTIONS[1]);
  expect(brewCalls(r.calls)).toEqual([]);
});

test("uninstall hands the reload to the user when caddy.run is manual", async () => {
  const mac = devsiteMac({ settings: { caddy: { run: "manual" } } });
  caddyRuns(mac);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("reload Caddy yourself, so it stops serving devsite's route");
  expect(r.stdout).toContain(`caddy reload --config ${mac.caddy.caddyfile} --adapter caddyfile`);
  expect(r.calls.some((c) => c.cmd === "caddy")).toBe(false);
  expect(caddyText(mac)).toBe("");
});

test("uninstall with no terminal prints the Caddy plan and its diff, and changes nothing", async () => {
  const mac = devsiteMac({ node: false, dnsmasq: false, secret: false });
  const before = caddyText(mac);
  const r = await uninstall(mac, { node: false, stdin: fakeStdin("", false) });
  expect(r.status).toBe(1);
  expect(r.stdout).toContain("Your Caddy config");
  expect(r.stdout).toContain("-import devsite.d/*.caddy # devsite");
  expect(caddyText(mac)).toBe(before);
});

// --- what the user or other Macs also use: the split DNS route, the CA trust, Homebrew ---

const ROUTE_QUESTION = "Delete the internal split DNS route from your tailnet? [Y/n]";
const TRUST_QUESTION = "Stop trusting Caddy's local CA on this Mac? [y/N]";

// This Mac's node and the other Mac's node over the two-Mac helper, with this Mac's node as the one uninstall stops; otherMac: whether the other Mac's node still runs.
async function macsWithRoute(route: Route, otherMac: boolean) {
  const api = fakeSplitDnsApi(route);
  const { here, there } = await twoMacs();
  if (!otherMac) await there.stop();
  process.env.DEVSITE_NODE = here.url;
  return { api, node: here };
}

test("uninstall on the last Mac asks before it deletes the split DNS route, and a y clears it with the stored secret", async () => {
  const mac = devsiteMac();
  const { api, node } = await macsWithRoute([THIS_MAC.ip], false);
  const r = await uninstall(mac, { node, api });
  expect(r.status).toBe(0);
  const part = r.stdout.slice(r.stdout.indexOf("The split DNS route"));
  expect(part.slice(0, part.indexOf(ROUTE_QUESTION))).toContain(THIS_MAC.ip);
  expect(api.state.route).toBeNull();
  expect(api.state.clears).toBe(1);
  expect(r.stdout).toContain("The internal split DNS route is deleted.");
  expect(mac.secret).toBe(false);
});

test("devsite.app deletes the route after the y to the plan and before the steps remove devsite.app and the secret, with no read of the secret", async () => {
  const mac = devsiteMac();
  const { api, node } = await macsWithRoute([THIS_MAC.ip], false);
  const r = await uninstall(mac, { node, api });
  expect(r.status).toBe(0);
  const plan = r.stdout.indexOf("Remove devsite from this Mac?");
  const question = r.stdout.indexOf(ROUTE_QUESTION);
  expect(question).toBeGreaterThan(plan);
  expect(r.stdout.indexOf("Step 1 of 4:", question)).toBeGreaterThan(question);
  const ran = r.calls.map(line);
  const cleared = ran.findIndex((c) =>
    c.endsWith("/devsite.app/Contents/MacOS/devsite delete-route"),
  );
  expect(cleared).toBeGreaterThan(-1);
  expect(cleared).toBeLessThan(ran.findIndex((c) => c.endsWith("--args unregister")));
  expect(cleared).toBeLessThan(
    ran.findIndex((c) => c.startsWith("security delete-generic-password")),
  );
  expect(ran.filter((c) => c.includes("find-generic-password") && c.includes("-w"))).toEqual([]);
  expect(api.state.clears).toBe(1);
});

test("a secret stored before devsite.app stored it: uninstall reads it through security and deletes the route itself", async () => {
  const mac = devsiteMac();
  mac.oldSecret = true;
  const { api, node } = await macsWithRoute([THIS_MAC.ip], false);
  const r = await uninstall(mac, { node, api });
  expect(r.status).toBe(0);
  const ran = r.calls.map(line);
  expect(ran.filter((c) => c.endsWith("-route"))).toEqual([]);
  expect(ran).toContain(
    "security find-generic-password -s devsite -a tailscale-oauth-client-secret -w",
  );
  expect(api.state.route).toBeNull();
  expect(api.state.clears).toBe(1);
  expect(r.stdout).toContain("The internal split DNS route is deleted.");
});

test("uninstall on the last Mac answered n at the route question leaves the route", async () => {
  const mac = devsiteMac();
  const { api, node } = await macsWithRoute([THIS_MAC.ip], false);
  const r = await uninstall(mac, {
    node,
    api,
    stdin: fakeStdin(["y", "n", "y", ...ENTERS], true),
  });
  expect(r.status).toBe(0);
  expect(r.stdout).toContain(ROUTE_QUESTION);
  expect(api.state.route).toEqual([THIS_MAC.ip]);
  expect(r.stdout).toContain("The internal split DNS route stays.");
});

test("uninstall leaves the split DNS route to the takeover and asks nothing when another Mac's node answers", async () => {
  const mac = devsiteMac();
  const { api, node } = await macsWithRoute([THIS_MAC.ip], true);
  const r = await uninstall(mac, { node, api });
  expect(r.status).toBe(0);
  expect(r.stdout).not.toContain(ROUTE_QUESTION);
  expect(r.stdout).toContain(
    `${OTHER_MAC.name}'s node answers, so it takes over the split DNS route.`,
  );
  expect(api.state.clears).toBe(0);
});

test("uninstall asks nothing about a split DNS route that names no Mac", async () => {
  const mac = devsiteMac();
  const { api, node } = await macsWithRoute(null, false);
  const r = await uninstall(mac, { node, api });
  expect(r.status).toBe(0);
  expect(r.stdout).not.toContain(ROUTE_QUESTION);
  expect(api.state.clears).toBe(0);
});

test("uninstall says it leaves the route when Tailscale's API gives no answer, and names the admin console", async () => {
  const mac = devsiteMac();
  const { api, node } = await macsWithRoute([THIS_MAC.ip], false);
  api.state.down = true;
  const r = await uninstall(mac, { node, api });
  expect(r.status).toBe(0);
  expect(r.stdout).not.toContain(ROUTE_QUESTION);
  expect(r.stdout).toContain(
    "devsite could not read the split DNS route from Tailscale's API, so it leaves the route.",
  );
  expect(r.stdout).toContain("https://login.tailscale.com/admin/dns");
});

test("uninstall prints the Trust credentials page link for the OAuth client it cannot delete", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain(TRUST_CREDENTIALS_URL);
  const none = devsiteMac({ secret: false });
  expect((await uninstall(none)).stdout).not.toContain(TRUST_CREDENTIALS_URL);
});

test("uninstall asks before sudo caddy untrust, keeps the trust on Enter, and never deletes the CA files", async () => {
  const mac = devsiteMac({ dnsmasq: false });
  mac.trusted = true;
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  expect(r.stdout).toContain(TRUST_QUESTION);
  expect(r.stdout).toContain("This Mac still trusts Caddy's local CA.");
  expect(r.calls.some((c) => c.cmd === "sudo")).toBe(false);
});

test("uninstall answered y at the CA question runs caddy untrust with sudo on the root in Caddy's storage, and keeps the file", async () => {
  const mac = devsiteMac({ dnsmasq: false });
  mac.trusted = true;
  const r = await uninstall(mac, { stdin: fakeStdin(["y", "y", "y", ...ENTERS], true) });
  expect(r.status).toBe(0);
  const root = join(mac.caddy.storage, "pki", "authorities", "local", "root.crt");
  expect(sudoScripts(r.calls)).toEqual([`caddy untrust --cert ${root}`]);
  expect(existsSync(root)).toBe(true);
  expect(r.stdout).toContain("This Mac no longer trusts Caddy's local CA.");
});

test("uninstall asks nothing about a CA this Mac does not trust", async () => {
  const mac = devsiteMac();
  const r = await uninstall(mac);
  expect(r.stdout).not.toContain(TRUST_QUESTION);
});

const BREW_QUESTIONS = [
  "Stop Caddy's Homebrew service (brew services stop caddy)? [y/N]",
  "Uninstall Caddy (brew uninstall caddy)? [y/N]",
  "Uninstall dnsmasq (brew uninstall dnsmasq)? [y/N]",
] as const;
const brewCalls = (calls: CommandCall[]) =>
  calls
    .filter((c) => c.cmd === "brew" && c.args[0] !== "--prefix" && c.args[1] !== "info")
    .map(line);

function withBrew(mac: Mac) {
  mac.brewService = true;
  mkdirSync(join(mac.caddy.prefix, "opt", "dnsmasq"), { recursive: true });
}

test("uninstall asks once for each Homebrew item, and Enter keeps each one", async () => {
  const mac = devsiteMac();
  withBrew(mac);
  const r = await uninstall(mac);
  expect(r.status).toBe(0);
  const at = BREW_QUESTIONS.map((q) => r.stdout.indexOf(q));
  expect(at.every((i) => i > 0)).toBe(true);
  expect(at).toEqual([...at].sort((a, b) => a - b));
  for (const q of BREW_QUESTIONS) expect(r.stdout.split(q)).toHaveLength(2);
  expect(brewCalls(r.calls)).toEqual([]);
});

test("uninstall answered y at each Homebrew question stops the service, then uninstalls Caddy and dnsmasq", async () => {
  const mac = devsiteMac();
  withBrew(mac);
  const r = await uninstall(mac, { stdin: fakeStdin(["y", "y", "y", "y", "y"], true) });
  expect(r.status).toBe(0);
  expect(brewCalls(r.calls)).toEqual([
    "brew services stop caddy",
    "brew uninstall caddy",
    "brew uninstall dnsmasq",
  ]);
});

test("uninstall asks nothing about a Homebrew item that is not installed", async () => {
  const mac = devsiteMac({ caddy: { installed: false } });
  const r = await uninstall(mac);
  for (const q of BREW_QUESTIONS) expect(r.stdout).not.toContain(q);
});

test("uninstall run again after devsite's files are gone still asks the CA and Homebrew questions that apply", async () => {
  const mac = bareMac();
  mac.trusted = true;
  const r = await uninstall(mac, { node: false, stdin: fakeStdin(ENTERS, true) });
  expect(r.status).toBe(0);
  expect(r.stdout).not.toContain("Nothing to remove");
  expect(r.stdout).toContain("devsite has no files on this Mac.");
  expect(r.stdout).toContain(TRUST_QUESTION);
  expect(r.stdout).toContain(BREW_QUESTIONS[1]);
  expect(brewCalls(r.calls)).toEqual([]);
});

test("uninstall with no terminal on a Mac with nothing of devsite's asks nothing and exits 0", async () => {
  const mac = bareMac();
  const r = await uninstall(mac, { node: false, stdin: fakeStdin("", false) });
  expect(r.status).toBe(0);
  expect(r.stdout).toContain("Nothing to remove: devsite has no files on this Mac.");
});
