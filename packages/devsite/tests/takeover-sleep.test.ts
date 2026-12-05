// The sleep of a machine and the split DNS route (#110): the stand-in sleep listener tells the node of each sleep and wake.
import { expect, setDefaultTimeout, test } from "bun:test";
import { useNodes } from "./node-helpers";
import {
  HEARTBEAT_MS,
  mainAlone,
  nodeBesideMain,
  routeIs,
  routeOf,
  sleepEvents,
  startMachines,
  until,
  useStandIns,
} from "./takeover-helpers";
import { OTHER_MACHINE, THIS_MACHINE } from "./two-machines";

useNodes();
// Each test waits through several heartbeat intervals.
setDefaultTimeout(15_000);
useStandIns();

test("a sleep of the main machine moves the route at once, and after its wake the machine follows the new main machine @devsite-node", async () => {
  const events = sleepEvents();
  const { api, here } = await startMachines([THIS_MACHINE.ip], {}, { hereEnv: events.env });
  await Bun.sleep(3 * HEARTBEAT_MS);
  const slept = Date.now();
  events.send("sleep");
  await until(routeIs(api, OTHER_MACHINE.ip), 5000);
  expect(Date.now() - slept).toBeLessThan(2 * HEARTBEAT_MS);
  await until(events.released, 1000);
  events.send("wake");
  await Bun.sleep(3 * HEARTBEAT_MS);
  expect(await routeOf(here)).toEqual({
    role: "follower",
    machine: OTHER_MACHINE.name,
    ip: OTHER_MACHINE.ip,
  });
  expect(api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});

test("a main machine that sleeps with no machine to take over is the main machine again after its wake @devsite-node", async () => {
  const events = sleepEvents();
  const { api, here } = await startMachines(
    [THIS_MACHINE.ip],
    { there: null },
    { hereEnv: events.env },
  );
  await Bun.sleep(2 * HEARTBEAT_MS);
  events.send("sleep");
  await until(events.released, 2000);
  events.send("wake");
  await Bun.sleep(3 * HEARTBEAT_MS);
  expect(await routeOf(here)).toEqual({ role: "main", ip: THIS_MACHINE.ip });
  expect(api.state.writes).toEqual([]);
});

test("a machine that goes to sleep while it takes over writes no route @devsite-node", async () => {
  const events = sleepEvents();
  const m = await nodeBesideMain(events.env);
  m.api.state.delayMs = 1000;
  const reads = m.api.state.reads;
  m.going();
  m.cut();
  // The vote reads the route again before it writes; the sleep comes during that read.
  await Bun.sleep(200);
  events.send("sleep");
  await until(events.released, 2000);
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(m.api.state.reads).toBeGreaterThan(reads);
  expect(m.api.state.writes).toEqual([]);
  expect((await routeOf(m.node)).role).toBe("unknown");
});

// The node closes the connection before it lets the sleep go on, but the stand-in main machine notices the close up to a millisecond after the listener notes the release, so only the close is checked.
test("a machine that goes to sleep closes its connection for heartbeats to the main machine @devsite-node", async () => {
  const events = sleepEvents();
  const m = await nodeBesideMain(events.env);
  events.send("sleep");
  await until(events.released, 2000);
  await until(() => m.closedAt() > 0, HEARTBEAT_MS);
});

test("a machine that goes to sleep does not vote for itself @devsite-node", async () => {
  const events = sleepEvents();
  const { ask } = await mainAlone(events.env);
  const votes = async () => {
    let body = "";
    for await (const chunk of await ask("/hello")) body += chunk;
    return (JSON.parse(body) as { routeWriter: boolean }).routeWriter;
  };
  expect(await votes()).toBe(true);
  events.send("sleep");
  await until(events.released, 2000);
  expect(await votes()).toBe(false);
  events.send("wake");
  await Bun.sleep(500);
  expect(await votes()).toBe(true);
});
