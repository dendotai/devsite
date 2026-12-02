// The split DNS route (#110) when the main Mac starts, stops, hangs, or cannot be reached: two real nodes (tests/takeover-helpers.ts).
import { expect, setDefaultTimeout, test } from "bun:test";
import { useNodes } from "./node-helpers";
import { HEARTBEAT_MS, routeIs, routeOf, startMacs, until } from "./takeover-helpers";
import { blockPorts, freePort, holdPort, OTHER_MAC, THIS_MAC } from "./two-macs";

useNodes();
// Each test waits through several heartbeat intervals.
setDefaultTimeout(15_000);

test("with no route, the main Mac's node writes its own IP, and the Mac that starts later follows it", async () => {
  const { api, there } = await startMacs(
    null,
    {},
    {
      beforeThere: (api) => until(routeIs(api, THIS_MAC.ip), 5000),
    },
  );
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([[THIS_MAC.ip]]);
  expect(await routeOf(there)).toEqual({ role: "follower", mac: THIS_MAC.name, ip: THIS_MAC.ip });
});

test("a Mac that starts reads the route first: the main Mac it names keeps it, though it sorts last", async () => {
  const { api, here } = await startMacs([THIS_MAC.ip]);
  await Bun.sleep(6 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([]);
  expect(await routeOf(here)).toEqual({ role: "main", ip: THIS_MAC.ip });
});

test("a clean stop of the main Mac's node moves the route at once", async () => {
  const { api, here } = await startMacs([THIS_MAC.ip]);
  await Bun.sleep(3 * HEARTBEAT_MS);
  const stopped = Date.now();
  await here.stop();
  await until(routeIs(api, OTHER_MAC.ip), 5000);
  expect(Date.now() - stopped).toBeLessThan(2 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([[OTHER_MAC.ip]]);
});

test("a main Mac that stops answering moves the route after 3 missed heartbeats, and leaves it there when it comes back", async () => {
  const { api, here } = await startMacs([THIS_MAC.ip]);
  await Bun.sleep(3 * HEARTBEAT_MS);
  const paused = Date.now();
  here.pause();
  await until(routeIs(api, OTHER_MAC.ip), 5000);
  // The last heartbeat came up to one interval before the pause.
  expect(Date.now() - paused).toBeGreaterThanOrEqual(2 * HEARTBEAT_MS);
  here.resume();
  await Bun.sleep(6 * HEARTBEAT_MS);
  expect(api.state.route).toEqual([OTHER_MAC.ip]);
  expect(api.state.writes).toEqual([[OTHER_MAC.ip]]);
  expect(await routeOf(here)).toEqual({ role: "follower", mac: OTHER_MAC.name, ip: OTHER_MAC.ip });
});

test("a main Mac that hangs while Tailscale still reaches it moves the route after 3 missed heartbeats", async () => {
  const { api, here } = await startMacs([THIS_MAC.ip], {}, { up: true });
  await Bun.sleep(3 * HEARTBEAT_MS);
  here.pause();
  await until(routeIs(api, OTHER_MAC.ip), 5000);
  expect(api.state.writes).toEqual([[OTHER_MAC.ip]]);
});

test("a main Mac whose node ends with no word while Tailscale still reaches it moves the route after 3 missed heartbeats", async () => {
  const { api, here } = await startMacs([THIS_MAC.ip], {}, { up: true });
  await Bun.sleep(3 * HEARTBEAT_MS);
  here.kill();
  await until(routeIs(api, OTHER_MAC.ip), 5000);
  expect(api.state.writes).toEqual([[OTHER_MAC.ip]]);
});

// The other Mac reaches this Mac's node on a port where a firewall closes every connection, as the macOS firewall does for a blocked program; this Mac calls the other Mac's node on a port where nothing listens. Each Mac's `tailscale ping` of the other gets a pong.
test("two Macs that are up and cannot reach each other's nodes leave the route with the main Mac", async () => {
  const blockedPort = await freePort();
  const unblock = await blockPorts(blockedPort, THIS_MAC.ip);
  try {
    const { api, there } = await startMacs(
      [THIS_MAC.ip],
      {},
      { up: true, thereEnv: { DEVSITE_PEER_PORT: String(blockedPort) } },
    );
    await Bun.sleep(12 * HEARTBEAT_MS);
    expect(api.state.writes).toEqual([]);
    expect(await routeOf(there)).toMatchObject({ role: "follower", ip: THIS_MAC.ip });
  } finally {
    await unblock();
  }
});

test("the Mac that takes over reads the route again and writes nothing when another Mac already moved it", async () => {
  const { api, here } = await startMacs([THIS_MAC.ip]);
  await Bun.sleep(3 * HEARTBEAT_MS);
  api.state.route = [OTHER_MAC.ip];
  await here.stop();
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([]);
});

test("a main Mac whose peer port another program holds sends its heartbeats from its fallback port, and moves back to the peer port, so the route stays", async () => {
  const peerPort = await freePort();
  const release = await holdPort(peerPort, THIS_MAC.ip);
  const { api, here, there } = await startMacs([THIS_MAC.ip], {}, { peerPort });
  await Bun.sleep(8 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([]);
  await release();
  await Bun.sleep(8 * HEARTBEAT_MS);
  const listeners = (
    (await (await fetch(`${here.url}/status`)).json()) as { tailnetListeners: unknown }
  ).tailnetListeners;
  expect(listeners).toEqual([{ address: `${THIS_MAC.ip}:${peerPort}` }]);
  expect(api.state.writes).toEqual([]);
  expect(await routeOf(there)).toEqual({
    role: "follower",
    mac: THIS_MAC.name,
    ip: THIS_MAC.ip,
  });
});
