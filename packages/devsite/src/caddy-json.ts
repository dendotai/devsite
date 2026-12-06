// devsite's part of a Caddy JSON config, as `uninstall` removes it until it moves into devsite.app (#227), which puts it in with the setup (apps/macos/Sources/DevsiteSetup/CaddyJson.swift). Each object carries an `@id` tag, so a removal touches only devsite's own objects and never one of the user's (#86).
import { readFileSync } from "node:fs";

export type CaddyConfig = Record<string, unknown>;

// A config file that parses as a JSON object; null for one that does not (another adapter's format) or cannot be read.
export function readJsonConfig(path: string): { text: string; config: CaddyConfig } | null {
  try {
    const text = readFileSync(path, "utf8");
    const config = JSON.parse(text) as unknown;
    return config !== null && typeof config === "object" && !Array.isArray(config)
      ? { text, config: config as CaddyConfig }
      : null;
  } catch {
    return null;
  }
}

// One admin API request. A PUT to a path whose last segment is an array index inserts there; any other PUT sets a key the config lacks. A DELETE takes no body.
// planLine: what the request does, as the plan prints it.
export type AdminOp = {
  method: "PUT" | "PATCH" | "DELETE";
  path: string;
  body: unknown;
  planLine: string;
};

export const SERVER = "devsite";
export const TAG = {
  policy: "devsite.tls",
  ask: "devsite.ask",
};

// The outermost object whose tag passes the test, searched in document order.
function findTaggedWhere(node: unknown, test: (tag: string) => boolean): CaddyConfig | undefined {
  if (Array.isArray(node)) {
    for (const v of node) {
      const found = findTaggedWhere(v, test);
      if (found !== undefined) return found;
    }
  } else if (node !== null && typeof node === "object") {
    const tag = (node as CaddyConfig)["@id"];
    if (typeof tag === "string" && test(tag)) return node as CaddyConfig;
    for (const v of Object.values(node)) {
      const found = findTaggedWhere(v, test);
      if (found !== undefined) return found;
    }
  }
  return undefined;
}

function valueAt(config: unknown, path: string[]): unknown {
  let node = config;
  for (const key of path) {
    if (node === null || typeof node !== "object") return undefined;
    node = (node as CaddyConfig)[key];
  }
  return node;
}

const urlOf = (path: string[]) => `/config/${path.map(encodeURIComponent).join("/")}`;

const isDevsiteTag = (tag: string) => tag.startsWith("devsite.");

function describeTag(tag: string): string {
  const inServer = tag.match(/^devsite\.(node|errors)\.(.+)$/);
  if (inServer?.[1] === "node") return `devsite's route in server ${inServer[2]}`;
  if (inServer?.[1] === "errors")
    return `the "devsite node not running" page in server ${inServer[2]}`;
  if (tag === TAG.policy) return "devsite's TLS policy";
  if (tag === TAG.ask) return "devsite's on-demand ask";
  return "devsite's object";
}

// The server init added holds nothing of the user's once devsite's routes are gone: no route, no error route, and no field init did not write.
function holdsOnlyDevsite(server: unknown): boolean {
  if (server === null || typeof server !== "object") return false;
  const s = server as { routes?: unknown; errors?: unknown };
  const errors = s.errors as { routes?: unknown } | undefined;
  const untagged = (list: unknown) =>
    Array.isArray(list) &&
    list.some((r) => {
      const tag = (r as CaddyConfig | null)?.["@id"];
      return typeof tag !== "string" || !isDevsiteTag(tag);
    });
  return (
    Object.keys(server).every((k) => ["listen", "routes", "errors"].includes(k)) &&
    (errors === undefined || Object.keys(errors).every((k) => k === "routes")) &&
    !untagged(s.routes) &&
    !untagged(errors?.routes)
  );
}

// The ops that delete devsite's part of config, in the order they run: the server init added, when nothing of the user's is in it, then each object tagged devsite.* that is left.
export function removalOps(config: CaddyConfig | null): AdminOp[] {
  let current: unknown = config ?? {};
  const ops: AdminOp[] = [];
  const push = (op: AdminOp) => {
    ops.push(op);
    current = applyOp(current, op);
  };
  const server = ["apps", "http", "servers", SERVER];
  if (holdsOnlyDevsite(valueAt(current, server))) {
    push({
      method: "DELETE",
      path: urlOf(server),
      body: null,
      planLine: `deletes the server ${SERVER}, which init added`,
    });
  }
  for (;;) {
    const t = findTaggedWhere(current, isDevsiteTag)?.["@id"] as string | undefined;
    if (t === undefined) break;
    push({
      method: "DELETE",
      path: `/id/${t}`,
      body: null,
      planLine: `deletes ${describeTag(t)} (${t})`,
    });
  }
  return ops;
}

// Removes the child of node that matches, from an array or an object; true once one is gone.
function removeChild(node: unknown, matches: (child: unknown, key: string) => boolean): boolean {
  if (node === null || typeof node !== "object") return false;
  for (const [key, v] of Object.entries(node)) {
    if (matches(v, key)) {
      if (Array.isArray(node)) node.splice(Number(key), 1);
      else delete (node as CaddyConfig)[key];
      return true;
    }
  }
  return false;
}

// What an op does to a config, as Caddy's admin API does it: for a JSON file init edits, and for the plan of the ops after it.
export function applyOp(config: unknown, op: AdminOp): unknown {
  const next = structuredClone(config ?? {}) as CaddyConfig;
  if (op.method === "DELETE" && op.path.startsWith("/id/")) {
    const tag = op.path.replace(/^\/id\//, "");
    const remove = (node: unknown): boolean =>
      node !== null &&
      typeof node === "object" &&
      (removeChild(node, (v) => (v as CaddyConfig | null)?.["@id"] === tag) ||
        Object.values(node).some(remove));
    if (!remove(next)) throw new Error(`unknown object ID '${tag}'`);
    return next;
  }
  if (op.method === "PATCH") {
    const tag = op.path.replace(/^\/id\//, "");
    const swap = (node: unknown): boolean => {
      if (node === null || typeof node !== "object") return false;
      for (const [key, v] of Object.entries(node)) {
        if (v !== null && typeof v === "object" && (v as CaddyConfig)["@id"] === tag) {
          (node as CaddyConfig)[key] = structuredClone(op.body);
          return true;
        }
        if (swap(v)) return true;
      }
      return false;
    };
    if (!swap(next)) throw new Error(`unknown object ID '${tag}'`);
    return next;
  }
  const path = op.path
    .replace(/^\/config\/?/, "")
    .split("/")
    .filter((p) => p !== "")
    .map(decodeURIComponent);
  if (path.length === 0) return op.method === "DELETE" ? null : structuredClone(op.body);
  const parent = valueAt(next, path.slice(0, -1)) as CaddyConfig | unknown[];
  const last = path[path.length - 1] as string;
  if (op.method === "DELETE") {
    if (!removeChild(parent, (_, key) => key === last))
      throw new Error(`${op.path} does not exist`);
    return next;
  }
  if (Array.isArray(parent)) parent.splice(Number(last), 0, structuredClone(op.body));
  else parent[last] = structuredClone(op.body);
  return next;
}

// The file keeps its own indent: a tab, a number of spaces, or none for a file on one line.
export function formatLike(text: string, config: unknown): string {
  const unit = text.match(/\n([ \t]+)\S/)?.[1];
  const indent = unit === undefined ? 0 : unit.startsWith("\t") ? "\t" : unit.length;
  return `${JSON.stringify(config, null, indent)}${text.endsWith("\n") ? "\n" : ""}`;
}
