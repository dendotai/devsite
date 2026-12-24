// The npm package's side of the node's API against node-api-samples.json, which the Swift tests read too (apps/macos/Tests/DevsiteNodeApiTests), so a value changed in one language fails the other's tests.
import { expect, test } from "vitest";
import pkg from "../package.json";
import { NODE_PORT, nodeUrl } from "../src/client.mjs";
import { devSiteName } from "../src/names.mjs";
import type { PeerState, RouteState, Status } from "../src/node-api";
import { isOlder } from "../src/version";
import samples from "./node-api-samples.json";
import { startTestNode, status, useNodes } from "./node-helpers";

useNodes();

test("the port", () => {
  expect(samples.nodePort).toBe(NODE_PORT);
});

test("with no DEVSITE_NODE, a client calls that port on this machine", () => {
  const guard = process.env.DEVSITE_NODE;
  delete process.env.DEVSITE_NODE;
  // Only the address: a request would reach this machine's real node.
  const url = nodeUrl();
  process.env.DEVSITE_NODE = guard;
  expect(url).toBe(`http://127.0.0.1:${samples.nodePort}`);
});

test("the name rule", () => {
  const nameOf = (name: string) => () => devSiteName({ devSite: { name } }, "package.json");
  for (const name of samples.names.valid) expect(nameOf(name)()).toBe(name);
  for (const name of samples.names.invalid) expect(nameOf(name)).toThrow("is not one DNS label");
});

test("the version comparison", () => {
  for (const { first, second, firstIsOlder } of samples.versions) {
    expect({ first, second, firstIsOlder: isOlder(first, second) }).toEqual({
      first,
      second,
      firstIsOlder,
    });
  }
});

test("a version with fewer parts reads the missing ones as 0", () => {
  expect([isOlder("2", "2.0.1"), isOlder("2.0.1", "2"), isOlder("2", "2.0.0")]).toEqual([
    true,
    false,
    false,
  ]);
});

test("GET /status", () => {
  const status: Status = {
    version: "2.1.0",
    pid: 4242,
    projects: {
      web: {
        project: "@acme/web",
        port: 52011,
        folder: "/Users/me/Projects/web",
        machine: "MacBook Pro",
        live: true,
        lastUsed: "2026-01-31T09:00:00Z",
        devsiteVersion: "2.1.0",
        startCommand: { cwd: "/Users/me/Projects/web", command: "bun dev" },
      },
      shop: {
        project: "shop",
        port: 52012,
        folder: "/Users/me/Projects/shop",
        machine: "MacBook Pro",
        live: false,
        lastUsed: "2026-01-30",
        devsiteVersion: "2.0.0",
      },
    },
    runtime: "/Applications/devsite.app/Contents/MacOS/devsite",
    answersOnTailnet: true,
    tailnetListeners: [
      { address: "100.64.0.1:47380" },
      { address: "[fd7a::1]:47380", error: "EADDRINUSE", fallback: "[fd7a::1]:47381" },
    ],
    route: { role: "main", ip: "100.64.0.1" },
    tailnetName: "MacBook Pro",
  };
  expect<unknown>(samples.status).toEqual(status);
});

test("the route states", () => {
  const routes: RouteState[] = [
    { role: "main", ip: "100.64.0.1" },
    { role: "follower", machine: "Mac mini", ip: "100.64.0.2" },
    { role: "no-secret" },
    { role: "unknown", why: "the route is not read yet" },
  ];
  expect<unknown>(samples.routes).toEqual(routes);
});

test("GET /peers", () => {
  const mini = { machine: "Mac mini", ip: "100.64.0.2", port: 47380 };
  const peers: PeerState[] = [
    { ...mini, state: "same-protocol" },
    { ...mini, state: "denied" },
    { ...mini, state: "refused" },
    { ...mini, state: "timeout" },
    { ...mini, state: "blocked" },
    { ...mini, state: "not-a-node" },
    { ...mini, port: 47381, state: "not-a-node", programOnUpMachine: true },
    { ...mini, state: "other-protocol", protocol: 2 },
    { ...mini, state: "other-protocol", protocol: null },
  ];
  expect<unknown>(samples.peers).toEqual(peers);
});

// `init` compares it with the newest release.
test("the real node's status names its devsite version @devsite-node", async () => {
  expect((await status(await startTestNode())).version).toBe(pkg.version);
});
