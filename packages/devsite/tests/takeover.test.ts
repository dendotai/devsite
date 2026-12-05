// The split DNS route (#110) when the main machine starts, stops, hangs, or cannot be reached: two real nodes (tests/takeover-helpers.ts).
import { expect, setDefaultTimeout, test } from "bun:test";
import { useNodes } from "./node-helpers";
import { HEARTBEAT_MS, routeIs, routeOf, startMachines, until } from "./takeover-helpers";
import { blockPorts, freePort, holdPort, OTHER_MACHINE, THIS_MACHINE } from "./two-machines";

useNodes();
// Each test waits through several heartbeat intervals.
setDefaultTimeout(15_000);

test("with no route, the main machine's node writes its own IP, and the machine that starts later follows it @devsite-node", async () => {
  const { api, there } = await startMachines(
    null,
    {},
    {
      beforeThere: (api) => until(routeIs(api, THIS_MACHINE.ip), 5000),
    },
  );
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([[THIS_MACHINE.ip]]);
  expect(await routeOf(there)).toEqual({
    role: "follower",
    machine: THIS_MACHINE.name,
    ip: THIS_MACHINE.ip,
  });
});

test("a machine that starts reads the route first: the main machine it names keeps it, though it sorts last @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip]);
  await Bun.sleep(6 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([]);
  expect(await routeOf(here)).toEqual({ role: "main", ip: THIS_MACHINE.ip });
});

test("a clean stop of the main machine's node moves the route at once @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip]);
  await Bun.sleep(3 * HEARTBEAT_MS);
  const stopped = Date.now();
  await here.stop();
  await until(routeIs(api, OTHER_MACHINE.ip), 5000);
  expect(Date.now() - stopped).toBeLessThan(2 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});

test("a main machine that stops answering moves the route after 3 missed heartbeats, and leaves it there when it comes back @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip]);
  await Bun.sleep(3 * HEARTBEAT_MS);
  const paused = Date.now();
  here.pause();
  await until(routeIs(api, OTHER_MACHINE.ip), 5000);
  // The last heartbeat came up to one interval before the pause.
  expect(Date.now() - paused).toBeGreaterThanOrEqual(2 * HEARTBEAT_MS);
  here.resume();
  await Bun.sleep(6 * HEARTBEAT_MS);
  expect(api.state.route).toEqual([OTHER_MACHINE.ip]);
  expect(api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
  expect(await routeOf(here)).toEqual({
    role: "follower",
    machine: OTHER_MACHINE.name,
    ip: OTHER_MACHINE.ip,
  });
});

test("a main machine that hangs while Tailscale still reaches it moves the route after 3 missed heartbeats @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip], {}, { up: true });
  await Bun.sleep(3 * HEARTBEAT_MS);
  here.pause();
  await until(routeIs(api, OTHER_MACHINE.ip), 5000);
  expect(api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});

test("a main machine whose node ends with no word while Tailscale still reaches it moves the route after 3 missed heartbeats @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip], {}, { up: true });
  await Bun.sleep(3 * HEARTBEAT_MS);
  here.kill();
  await until(routeIs(api, OTHER_MACHINE.ip), 5000);
  expect(api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});

// The other machine reaches this machine's node on a port where a firewall closes every connection, as the macOS firewall does for a blocked program; this machine calls the other machine's node on a port where nothing listens. Each machine's `tailscale ping` of the other gets a pong.
test("two machines that are up and cannot reach each other's nodes leave the route with the main machine @devsite-node", async () => {
  const blockedPort = await freePort();
  const unblock = await blockPorts(blockedPort, THIS_MACHINE.ip);
  try {
    const { api, there } = await startMachines(
      [THIS_MACHINE.ip],
      {},
      { up: true, thereEnv: { DEVSITE_PEER_PORT: String(blockedPort) } },
    );
    await Bun.sleep(12 * HEARTBEAT_MS);
    expect(api.state.writes).toEqual([]);
    expect(await routeOf(there)).toMatchObject({ role: "follower", ip: THIS_MACHINE.ip });
  } finally {
    await unblock();
  }
});

test("the machine that takes over reads the route again and writes nothing when another machine already moved it @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip]);
  await Bun.sleep(3 * HEARTBEAT_MS);
  api.state.route = [OTHER_MACHINE.ip];
  await here.stop();
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([]);
});

test("a main machine whose peer port another program holds sends its heartbeats from its fallback port, and moves back to the peer port, so the route stays @devsite-node", async () => {
  const peerPort = await freePort();
  const release = await holdPort(peerPort, THIS_MACHINE.ip);
  const { api, here, there } = await startMachines([THIS_MACHINE.ip], {}, { peerPort });
  await Bun.sleep(8 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([]);
  await release();
  await Bun.sleep(8 * HEARTBEAT_MS);
  const listeners = (
    (await (await fetch(`${here.url}/status`)).json()) as { tailnetListeners: unknown }
  ).tailnetListeners;
  expect(listeners).toEqual([{ address: `${THIS_MACHINE.ip}:${peerPort}` }]);
  expect(api.state.writes).toEqual([]);
  expect(await routeOf(there)).toEqual({
    role: "follower",
    machine: THIS_MACHINE.name,
    ip: THIS_MACHINE.ip,
  });
});
