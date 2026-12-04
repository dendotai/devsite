// A machine as init and doctor see it: a scratch Caddy dir, a test CA, a local mock of Caddy's admin API, and a real node in its own process.
import { afterEach, beforeAll } from "bun:test";
import { spawnSync } from "node:child_process";
import {
  mkdirSync,
  mkdtempSync,
  readdirSync,
  readFileSync,
  symlinkSync,
  writeFileSync,
} from "node:fs";
import { createServer, type Server } from "node:http";
import { type AddressInfo, createServer as createNetServer } from "node:net";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { type AdminOp, applyOp } from "../src/caddy-json";
import { NODE_ROUTE_FILE, renderGuardFile, renderNodeRoute } from "../src/commands/init";
import type { CliContext } from "../src/context";
import { scratchCaddyfile } from "./helpers";
import { startTestNode, type TestNode } from "./node-helpers";

export const HOST = "web.internal";

// The other CA comes with its key and its own served chain, so a test can import it as a second machine's root.
export type Pki = {
  root: string;
  rootKey: string;
  served: string;
  otherRoot: string;
  otherKey: string;
  otherServed: string;
};
export const pki: Pki = {
  root: "",
  rootKey: "",
  served: "",
  otherRoot: "",
  otherKey: "",
  otherServed: "",
};

function openssl(args: string[], cwd: string) {
  const r = spawnSync("openssl", args, { cwd, encoding: "utf8" });
  if (r.status !== 0) throw new Error(`openssl ${args.join(" ")}: ${r.stderr}`);
}

// Two CAs: the one in Caddy's storage (root → intermediate → leaf, the chain Caddy serves) and an unrelated one.
function makePki() {
  const dir = mkdtempSync(join(tmpdir(), "devsite-pki-"));
  const req = (name: string, cn: string) =>
    openssl(
      ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-days", "2"].concat([
        "-keyout",
        `${name}.key`,
        "-out",
        `${name}.crt`,
        "-subj",
        `/CN=${cn}`,
      ]),
      dir,
    );
  const signed = (name: string, cn: string, ca: string) => {
    openssl(
      ["req", "-newkey", "rsa:2048", "-nodes", "-keyout", `${name}.key`].concat([
        "-out",
        `${name}.csr`,
        "-subj",
        `/CN=${cn}`,
      ]),
      dir,
    );
    openssl(
      ["x509", "-req", "-in", `${name}.csr`, "-CA", `${ca}.crt`, "-CAkey", `${ca}.key`].concat([
        "-CAcreateserial",
        "-days",
        "2",
        "-out",
        `${name}.crt`,
      ]),
      dir,
    );
  };
  req("root", "Test Root");
  req("other", "Other Root");
  signed("inter", "Test Intermediate", "root");
  signed("leaf", HOST, "inter");
  signed("otherInter", "Other Intermediate", "other");
  signed("otherLeaf", HOST, "otherInter");
  const read = (n: string) => readFileSync(join(dir, `${n}.crt`), "utf8");
  const key = (n: string) => readFileSync(join(dir, `${n}.key`), "utf8");
  Object.assign(pki, {
    root: read("root"),
    rootKey: key("root"),
    served: read("leaf") + read("inter"),
    otherRoot: read("other"),
    otherKey: key("other"),
    otherServed: read("otherLeaf") + read("otherInter"),
  });
}

// --- the admin API mock ---

const servers: Server[] = [];

// Each suite calls this once at its top: a hook registered at this module's load would bind only to the first suite that imports it.
export function useMachine() {
  const saved = {
    admin: process.env.DEVSITE_CADDY_ADMIN,
    node: process.env.DEVSITE_NODE,
    home: process.env.DEVSITE_USER_HOME,
  };
  beforeAll(makePki);
  afterEach(async () => {
    process.env.DEVSITE_CADDY_ADMIN = saved.admin;
    process.env.DEVSITE_NODE = saved.node;
    process.env.DEVSITE_USER_HOME = saved.home;
    await Promise.all(nodes.splice(0).map((n) => n.stop()));
    await stopAdmin();
  });
}

// The live config the mock serves, which a scripted `caddy reload` of a JSON file replaces with loadAdminConfig.
let liveConfig: unknown = null;
export function loadAdminConfig(config: unknown) {
  liveConfig = config;
}

// Each PUT, PATCH and DELETE the mock took, in order.
export const adminWrites: { method: string; path: string; body: unknown }[] = [];

export const adminConfig = () => liveConfig;

// Serves `routes` as server srv0's route list, as Caddy's GET /config/apps/http/servers does, or `config` as the whole live config (GET /config/); `storage` as the live config's storage (Caddy answers null when there is none), and `caRoot` as the local CA's root, as GET /pki/ca/local does. A PUT, PATCH or DELETE changes the live config as Caddy's admin API does.
export async function mockAdmin(
  routes: unknown[],
  opts: { caRoot?: string; storage?: object; config?: object | null } = {},
) {
  adminWrites.length = 0;
  liveConfig =
    opts.config === undefined
      ? { apps: { http: { servers: { srv0: { listen: [":443"], routes } } } } }
      : opts.config;
  const json = (res: import("node:http").ServerResponse, body: unknown) => {
    res.setHeader("content-type", "application/json");
    res.end(JSON.stringify(body));
  };
  const server = createServer(async (req, res) => {
    if (req.method === "PUT" || req.method === "PATCH" || req.method === "DELETE") {
      let body = "";
      for await (const chunk of req) body += chunk;
      const op = {
        method: req.method,
        path: req.url ?? "",
        body: body === "" ? null : JSON.parse(body),
      };
      adminWrites.push(op);
      try {
        liveConfig = applyOp(liveConfig, { ...op, planLine: "" } as AdminOp);
      } catch (e) {
        res.statusCode = 404;
        json(res, { error: (e as Error).message });
        return;
      }
      res.end();
      return;
    }
    if (req.method !== "GET") {
      res.statusCode = 404;
      res.end();
      return;
    }
    if (req.url === "/config/") {
      json(res, liveConfig);
      return;
    }
    if (req.url === "/config/apps/http/servers") {
      json(
        res,
        (liveConfig as { apps?: { http?: { servers?: unknown } } } | null)?.apps?.http?.servers ??
          null,
      );
      return;
    }
    if (req.url === "/config/storage") {
      json(res, opts.storage ?? null);
      return;
    }
    if (req.url === "/pki/ca/local" && opts.caRoot !== undefined) {
      json(res, { id: "local", root_certificate: opts.caRoot });
      return;
    }
    res.statusCode = 404;
    res.end();
  });
  servers.push(server);
  await new Promise<void>((r) => server.listen(0, "127.0.0.1", r));
  process.env.DEVSITE_CADDY_ADMIN = `http://127.0.0.1:${(server.address() as AddressInfo).port}`;
}

// Caddy stops: every admin API mock closes.
export async function stopAdmin() {
  await Promise.all(
    servers.splice(0).map((s) => {
      s.closeAllConnections();
      return new Promise((r) => s.close(r));
    }),
  );
}

export function adminUp(): boolean {
  return servers.some(
    (s) =>
      s.listening &&
      process.env.DEVSITE_CADDY_ADMIN === `http://127.0.0.1:${(s.address() as AddressInfo).port}`,
  );
}

const BREW_CADDY_PID = 701;

// A machine whose Caddy admin API answers runs Caddy: where the test's runner shows no Caddy, ps shows Homebrew's Caddy as `brew services` runs it, as the user, with the environment its formula sets, and `brew services info` names its pid.
export function runningCaddy(
  inner: CliContext["runCommand"],
  env: CliContext["env"],
): CliContext["runCommand"] {
  // Whether the last ps showed this Caddy, so `brew services info` names its pid.
  let shown = false;
  return (cmd, args, opts) => {
    const r = inner(cmd, args, opts);
    const prefix = env.DEVSITE_BREW_PREFIX;
    if (cmd !== "ps" && cmd !== "brew") return r;
    if (prefix === undefined || !adminUp()) return r;
    const given = r.status === 0 ? r.stdout : "";
    const run = `${prefix}/opt/caddy/bin/caddy run --config ${prefix}/etc/Caddyfile`;
    if (cmd === "ps" && args[0] === "-axo") {
      shown = !/caddy run/.test(given);
      if (shown) return { status: 0, stdout: `${given}  ${BREW_CADDY_PID}     1 me  ${run}\n` };
    }
    if (cmd === "ps" && args[0] === "-E" && args.at(-1) === String(BREW_CADDY_PID)) {
      const vars = `HOME=${env.DEVSITE_USER_HOME} XDG_DATA_HOME=${prefix}/var/lib`;
      return { status: 0, stdout: `${run} ${vars}\n` };
    }
    if (cmd === "brew" && args[0] === "services" && args[1] === "info" && shown) {
      const log_path = `${prefix}/var/log/caddy.log`;
      const service = { name: "caddy", pid: BREW_CADDY_PID, loaded: true, log_path };
      return { status: 0, stdout: JSON.stringify([service]) };
    }
    return r;
  };
}

// What `openssl s_client` to 127.0.0.1:443 gives: `served`, while Caddy runs; nothing, as for a closed port, while it does not.
export const servedWhileUp = (served: string) =>
  adminUp() ? { stdout: served } : { status: 1, stdout: "" };

// devsite's route as Caddy holds it once it loaded devsite.d: what `caddy adapt` makes of the files init writes.
export function nodeRoute(): unknown {
  const dir = mkdtempSync(join(tmpdir(), "devsite-adapt-"));
  writeFileSync(join(dir, "guard.caddy"), renderGuardFile());
  writeFileSync(join(dir, NODE_ROUTE_FILE), renderNodeRoute());
  writeFileSync(join(dir, "Caddyfile"), `import ${join(dir, NODE_ROUTE_FILE)}\n`);
  const r = spawnSync("caddy", ["adapt", "--config", join(dir, "Caddyfile")], { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`caddy adapt failed: ${r.stderr}`);
  const servers = JSON.parse(r.stdout).apps.http.servers as Record<string, { routes: unknown[] }>;
  return Object.values(servers)[0]?.routes[0];
}

// --- the node ---

const nodes: TestNode[] = [];

// The node's call to itself on its Tailscale IP goes to a firewall that closes every connection, as the macOS firewall does for a runtime it blocks. Resolves to the call that stops it.
export async function blockSelfCall() {
  const firewall = createNetServer((socket) => socket.destroy());
  await new Promise<void>((r) => firewall.listen(0, "127.0.0.1", r));
  process.env.DEVSITE_SELF_AT = `127.0.0.1:${(firewall.address() as AddressInfo).port}`;
  return () => {
    delete process.env.DEVSITE_SELF_AT;
    return new Promise((r) => firewall.close(r));
  };
}

// A real node (tests/node-helpers.ts) on a free port, the test's home, and the stand-ins the test set, with each project registered as `bun dev` registers it. Its dev server ports answer nothing, so no project is live.
export async function useNodeWith(
  projects: Record<string, { folder?: string; devsiteVersion?: string }> = {},
  { peerPort }: { peerPort?: number } = {},
) {
  const node = await startTestNode(process.env.DEVSITE_USER_HOME, {
    peerPort,
    env: { DEVSITE_FAKE_TAILSCALE: process.env.DEVSITE_FAKE_TAILSCALE ?? "" },
  });
  nodes.push(node);
  process.env.DEVSITE_NODE = node.url;
  let port = 1;
  for (const [name, p] of Object.entries(projects)) {
    await fetch(`${node.url}/projects/${name}`, {
      method: "PUT",
      body: JSON.stringify({
        port: port++,
        folder: p.folder ?? `/Users/me/Projects/${name}`,
        ...p,
      }),
    });
  }
  return node;
}

// --- the scratch Caddy dir ---

export type Machine = {
  caddyfile: string;
  dir: string;
  storage: string;
  prefix: string;
  home: string;
};

// A Caddy dir as init leaves it: Homebrew's caddy binary in the scratch prefix (unless `installed` is false), a Caddyfile that pins storage and asks the node (or `caddyfile`, with STORAGE standing for the storage path), the CA root in that storage, and devsite.d with devsite's route and guard snippet (unless `devsiteFiles` is false). A fresh home holds devsite's own files.
export function setUpMachine(
  opts: {
    root?: string | null;
    caddyfile?: string;
    installed?: boolean;
    devsiteFiles?: boolean;
  } = {},
): Machine {
  const caddyfile = scratchCaddyfile();
  const dir = dirname(caddyfile);
  const prefix = dirname(dir);
  if (opts.installed !== false) installCaddy(prefix);
  const storage = join(dir, "storage");
  const text = opts.caddyfile ?? SET_UP_CADDYFILE;
  writeFileSync(caddyfile, text.replaceAll("STORAGE", storage));
  const root = opts.root === undefined ? pki.root : opts.root;
  if (root !== null) {
    const local = join(storage, "pki", "authorities", "local");
    mkdirSync(local, { recursive: true });
    writeFileSync(join(local, "root.crt"), root);
  }
  const home = mkdtempSync(join(tmpdir(), "devsite-home-"));
  process.env.DEVSITE_USER_HOME = home;
  if (opts.devsiteFiles !== false) {
    mkdirSync(join(dir, "devsite.d"));
    writeFileSync(join(dir, "devsite.d", NODE_ROUTE_FILE), renderNodeRoute());
    writeFileSync(join(dir, "devsite.d", "guard.caddy"), renderGuardFile());
  }
  return { caddyfile, dir, storage, prefix, home };
}

// Homebrew's caddy binary under a prefix, as `brew install caddy` lays it out: the formula under opt/, and bin/caddy a link to it.
export function installCaddy(prefix: string) {
  mkdirSync(join(prefix, "opt", "caddy", "bin"), { recursive: true });
  writeFileSync(join(prefix, "opt", "caddy", "bin", "caddy"), "");
  mkdirSync(join(prefix, "bin"), { recursive: true });
  symlinkSync(join(prefix, "opt", "caddy", "bin", "caddy"), join(prefix, "bin", "caddy"));
}

// devsite's route file as an older devsite left it, so init rewrites it.
export function staleRoute(m: Machine): Machine {
  writeFileSync(
    join(m.dir, "devsite.d", NODE_ROUTE_FILE),
    `# an older devsite\n${renderNodeRoute()}`,
  );
  return m;
}

// A Caddyfile with a global options block of the user's own, as init leaves it: init keeps the block as it is.
export const USER_CADDYFILE = [
  "{",
  "\temail dev@example.com",
  "\tstorage file_system {",
  '\t\troot "STORAGE"',
  "\t}",
  "\ton_demand_tls {",
  "\t\task http://127.0.0.1:47380/tls-allowed",
  "\t}",
  "}",
  "",
  "import devsite.d/*.caddy # devsite",
  "",
].join("\n");

// The Caddyfile init writes on a machine with no Caddyfile and Caddy's storage at STORAGE.
export const SET_UP_CADDYFILE = [
  "{",
  "\t# Pin PKI storage so Caddy's local CA is the SAME no matter how Caddy runs",
  "\t# it (the always-on service vs a foreground process). Every device trusts",
  "\t# this one CA root: STORAGE/pki/authorities/local/root.crt",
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
].join("\n");

// Every file under dir with its content: a run that wrote nothing leaves it equal.
export function snapshot(dir: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const f of readdirSync(dir, { recursive: true, withFileTypes: true })) {
    if (f.isFile()) {
      const p = join(f.parentPath, f.name);
      out[p] = readFileSync(p, "utf8");
    }
  }
  return out;
}
