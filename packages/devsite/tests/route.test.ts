// Caddy's one route for every devsite name, the LAN guard, and the "node not running" page, checked through the real `caddy adapt`, which is what a reload loads.
import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { writeCaddyFiles } from "./node-helpers";

// The Caddyfile the setup writes on a machine with no Caddyfile and Caddy's storage at STORAGE.
const SET_UP_CADDYFILE = [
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

const PAGE = [
  "<title>devsite</title>",
  "<style> a { color: red; } </style>",
  "",
  "<p>down</p>",
].join("\n");

type Handler = Record<string, unknown> & { handler: string };
type ErrorRoute = { handle: { routes: { handle: Handler[] }[] }[] };

type Config = {
  apps: {
    http: {
      servers: Record<
        string,
        {
          routes: {
            match: { host: string[] }[];
            handle: { routes: { match?: unknown[]; handle: Handler[] }[] }[];
          }[];
          errors: {
            routes: { handle: { routes: { handle: { routes: ErrorRoute[] }[] }[] }[] }[];
          };
        }
      >;
    };
    tls: { automation: { policies: unknown[]; on_demand: unknown } };
  };
};

// devsite's files laid out as the setup lays them out, behind a Caddyfile as the setup writes it, adapted by the real Caddy. page: the "node not running" page; the shipped one when left out.
function adapt(page?: string): Config {
  const dir = mkdtempSync(join(tmpdir(), "devsite-route-"));
  writeCaddyFiles(dir, page);
  const caddyfile = SET_UP_CADDYFILE.replaceAll("STORAGE", join(dir, "storage")).replace(
    "import devsite.d/*.caddy",
    `import ${join(dir, "*.caddy")}`,
  );
  writeFileSync(join(dir, "Caddyfile"), caddyfile);
  const r = spawnSync("caddy", ["adapt", "--config", join(dir, "Caddyfile")], { encoding: "utf8" });
  if (r.status !== 0) throw new Error(`caddy adapt failed: ${r.stderr}`);
  return JSON.parse(r.stdout);
}

// The handlers of the last error route: the node did not answer, and the request went to no main machine (tests/pass-to-main.test.ts).
const downHandlers = (c: Config) =>
  server(c).errors.routes[0]?.handle[0]?.routes[0]?.handle[0]?.routes.at(-1)?.handle[0]?.routes[0]
    ?.handle ?? [];

const server = (c: Config) =>
  Object.values(c.apps.http.servers)[0] as Config["apps"]["http"]["servers"][string];

test("one route takes every .internal and .localhost name, and guards it before it proxies to the node @caddy", () => {
  const route = server(adapt(PAGE)).routes[0];
  expect(route?.match).toEqual([{ host: ["*.internal", "*.localhost"] }]);
  const [, guard, toMain, proxy] = route?.handle[0]?.routes ?? [];
  expect(guard).toEqual({
    match: [{ not: [{ remote_ip: { ranges: ["127.0.0.1", "::1", "100.64.0.0/10"] } }] }],
    handle: [{ handler: "static_response", abort: true }],
  });
  expect(toMain?.match).toEqual([{ header: { "Devsite-Pass": ["to-main"] } }]);
  expect(proxy?.handle).toMatchObject([
    { handler: "reverse_proxy", upstreams: [{ dial: "127.0.0.1:47380" }] },
  ]);
});

test("Caddy compresses only an answer another machine's node relays, which crosses the tailnet @caddy", () => {
  const routes = server(adapt(PAGE)).routes[0]?.handle[0]?.routes ?? [];
  const encoding = routes.filter((route) =>
    route.handle?.some((handler) => handler.handler === "encode"),
  );
  expect(encoding).toHaveLength(1);
  expect(encoding[0]?.match).toEqual([{ header: { "Devsite-Relayed": ["*"] } }]);
  expect(encoding[0]?.handle[0]).toMatchObject({
    handler: "encode",
    encodings: { zstd: {}, gzip: {} },
  });
});

test("Caddy holds at most 100 connections to the node, under its listen queue @caddy", () => {
  const proxy = server(adapt(PAGE)).routes[0]?.handle[0]?.routes[3]?.handle[0];
  expect(proxy?.transport).toEqual({ protocol: "http", max_conns_per_host: 100 });
});

test("every answer but a WebSocket's 101 tells the browser not to use HTTP/3 @caddy", () => {
  const proxy = server(adapt(PAGE)).routes[0]?.handle[0]?.routes[3]?.handle[0];
  expect(proxy?.handle_response).toEqual([
    {
      match: { status_code: [2, 3, 4, 5] },
      routes: [
        {
          handle: [
            { handler: "headers", response: { deferred: true, set: { "Alt-Svc": ["clear"] } } },
            { handler: "copy_response" },
          ],
        },
      ],
    },
  ]);
});

test("Caddy signs each name's certificate at its first handshake, from its own CA, after it asks the node @caddy", () => {
  const c = adapt(PAGE);
  expect(c.apps.tls.automation.policies).toEqual([
    {
      subjects: ["*.internal", "*.localhost"],
      issuers: [{ module: "internal", lifetime: 432000000000000 }],
      on_demand: true,
    },
  ]);
  expect(c.apps.tls.automation.on_demand).toEqual({
    permission: { endpoint: "http://127.0.0.1:47380/tls-allowed", module: "http" },
  });
});

test("a node that does not answer: Caddy answers the 'node not running' page as HTML, with 502 @caddy", () => {
  const handlers = downHandlers(adapt(PAGE));
  expect(handlers[0]).toEqual({
    handler: "headers",
    response: {
      set: {
        "Alt-Svc": ["clear"],
        "Cache-Control": ["no-store"],
        Connection: ["close"],
        "Content-Type": ["text/html; charset=utf-8"],
      },
    },
  });
  expect(handlers[1]).toEqual({ handler: "static_response", status_code: 502, body: PAGE });
});

test("the shipped 'node not running' page passes the render checks @caddy", () => {
  expect(downHandlers(adapt())[1]?.body).toContain("the devsite node is not running");
});
