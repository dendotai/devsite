// The connection for heartbeats between a node and the main machine (#110), against a stand-in for one of the two nodes (tests/takeover-helpers.ts).
import { expect, setDefaultTimeout, test } from "bun:test";
import { useNodes } from "./node-helpers";
import {
  HEARTBEAT_MS,
  mainAlone,
  nodeBesideMain,
  routeIs,
  routeOf,
  startMachines,
  until,
  useStandIns,
} from "./takeover-helpers";
import { OTHER_MACHINE, THIS_MACHINE } from "./two-machines";

useNodes();
// Each test waits through several heartbeat intervals.
setDefaultTimeout(15_000);
useStandIns();

test("a main machine that no node follows finds out that the route moved @devsite-node", async () => {
  const { api, here } = await startMachines([THIS_MACHINE.ip], { there: null });
  await Bun.sleep(3 * HEARTBEAT_MS);
  api.state.route = [OTHER_MACHINE.ip];
  await Bun.sleep(18 * HEARTBEAT_MS);
  expect((await routeOf(here)).role).toBe("follower");
});

test("a main machine that loses a follower reads the route again, and once more after Tailscale's API gave no answer @devsite-node", async () => {
  const { api, here, ask } = await mainAlone({ DEVSITE_HEARTBEAT_MS: "5000" });
  const role = async () => (await routeOf(here)).role;
  const follower = await ask("/heartbeats");
  expect(follower.statusCode).toBe(200);
  api.state.route = [OTHER_MACHINE.ip];
  api.state.down = true;
  follower.destroy();
  await Bun.sleep(600);
  expect(await role()).toBe("main");
  api.state.down = false;
  await Bun.sleep(1000);
  expect(await role()).toBe("follower");
  expect(api.state.writes).toEqual([]);
});

test("a cut connection to the main machine moves the route after 3 missed heartbeats @devsite-node", async () => {
  const m = await nodeBesideMain();
  const lastHeartbeat = await m.heartbeat();
  m.cut();
  await until(routeIs(m.api, OTHER_MACHINE.ip), 5000);
  expect(Date.now() - lastHeartbeat).toBeGreaterThanOrEqual(3 * HEARTBEAT_MS);
  // The node counts once each interval, then asks for votes and writes.
  expect(Date.now() - lastHeartbeat).toBeLessThan(6 * HEARTBEAT_MS);
  expect(m.api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});

test("a connection to the main machine that is cut and comes back at once moves nothing @devsite-node", async () => {
  const m = await nodeBesideMain();
  m.cut();
  await m.back();
  await until(() => m.opened() === 2, 3 * HEARTBEAT_MS);
  await Bun.sleep(5 * HEARTBEAT_MS);
  expect(m.api.state.writes).toEqual([]);
});

test("a node whose old main machine still sends heartbeats finds out that the route moved, and takes over when the new main machine is gone @devsite-node", async () => {
  const m = await nodeBesideMain();
  // A third machine took the route over, and no node answers there.
  m.api.state.route = ["100.90.9.9"];
  await until(routeIs(m.api, OTHER_MACHINE.ip), 14_000);
  expect(m.api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});

test("a main machine that goes while this node reads the route moves it at once @devsite-node", async () => {
  const m = await nodeBesideMain();
  m.api.state.delayMs = 300;
  const read = fetch(`${m.node.url}/route`, { method: "POST" });
  await Bun.sleep(100);
  m.going();
  const went = Date.now();
  m.cut();
  await until(routeIs(m.api, OTHER_MACHINE.ip), 5000);
  // The read that runs, the read before the write, and the write.
  expect(Date.now() - went).toBeLessThan(3 * 300 + HEARTBEAT_MS);
  await read;
});

test("a main machine that stalls for less than 3 heartbeats sends the next one at once @devsite-node", async () => {
  const heartbeatMs = 1000;
  const { here, ask } = await mainAlone({ DEVSITE_HEARTBEAT_MS: String(heartbeatMs) });
  const heartbeats = await ask("/heartbeats");
  let at = 0;
  let count = 0;
  heartbeats.on("data", () => {
    at = Date.now();
    count += 1;
  });
  await until(() => count >= 2, 5000);
  const before = at;
  const seen = count;
  here.pause();
  await Bun.sleep(2.5 * heartbeatMs);
  here.resume();
  await until(() => count > seen, 5000);
  expect(at - before).toBeLessThan(3 * heartbeatMs);
  heartbeats.destroy();
});
