// Which machine writes the split DNS route (#110): the secret, the vote among the nodes that answer, and the setup a machine needs to serve .internal names.
import { expect, setDefaultTimeout, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { startTestNode, useNodes } from "./node-helpers";
import { serving } from "./serving";
import { fakeSplitDnsApi, SECRET } from "./split-dns-api";
import { HEARTBEAT_MS, keychain, routeIs, routeOf, startMachines, until } from "./takeover-helpers";
import { freePort, OTHER_MACHINE, statusJson, THIS_MACHINE } from "./two-machines";

useNodes();
// Each test waits through several heartbeat intervals.
setDefaultTimeout(15_000);

test("a machine with no secret in its Keychain never writes the route; the machine that has one takes it over @devsite-node", async () => {
  const { api } = await startMachines(null, { there: null });
  await until(routeIs(api, THIS_MACHINE.ip), 5000);
  expect(api.state.writes).toEqual([[THIS_MACHINE.ip]]);
});

test("a node reads a replaced secret at once when init asks it for the route @devsite-node", async () => {
  const dir = keychain(SECRET);
  const { here } = await startMachines(
    [THIS_MACHINE.ip],
    {},
    { hereEnv: { DEVSITE_FAKE_SECURITY: dir } },
  );
  await Bun.sleep(3 * HEARTBEAT_MS);
  expect((await routeOf(here)).role).toBe("main");
  writeFileSync(join(dir, "secret"), "tskey-client-k999CNTRL-wrong");
  const res = await fetch(`${here.url}/route`, { method: "POST" });
  expect(await res.json()).toEqual({ role: "unknown", why: "Tailscale's API gave no answer" });
});

test("a machine whose secret Tailscale refuses does not hold up the takeover of another @devsite-node", async () => {
  // The other machine sorts first; its secret is refused.
  const { api } = await startMachines(null, { there: "tskey-client-k999CNTRL-wrong" });
  await until(routeIs(api, THIS_MACHINE.ip), 5000);
  api.state.route = ["100.90.9.9"];
  await until(routeIs(api, THIS_MACHINE.ip), 14_000);
});

// Two loopback addresses allow one real node and one more voter, so the other voter is a server that answers as a node holding a secret does.
async function nodeBesideVoter(voter: { name: string; online: boolean }) {
  const api = fakeSplitDnsApi(null);
  const peerPort = await freePort();
  const other = createServer((_req, res) => {
    res.writeHead(200, { "devsite-protocol": "1", "content-type": "application/json" });
    res.end(JSON.stringify({ routeWriter: true }));
  });
  await new Promise<void>((r) => other.listen(peerPort, THIS_MACHINE.ip, r));
  const status = statusJson(OTHER_MACHINE, [{ ip: THIS_MACHINE.ip, name: voter.name }]);
  for (const p of Object.values(status.Peer)) p.Online = voter.online;
  await startTestNode(undefined, {
    peerPort,
    env: {
      DEVSITE_TAILSCALE_API: api.url,
      DEVSITE_HEARTBEAT_MS: String(HEARTBEAT_MS),
      DEVSITE_FAKE_SECURITY: keychain(SECRET),
      ...(await serving(OTHER_MACHINE.ip)),
    },
    tailnet: { status },
  });
  await Bun.sleep(4 * HEARTBEAT_MS);
  other.closeAllConnections();
  other.close();
  return api.state.writes;
}

test("of the nodes that answer, only the machine whose device name sorts first writes @devsite-node", async () => {
  expect(await nodeBesideVoter({ name: "Alpha machine", online: true })).toEqual([]);
  expect(await nodeBesideVoter({ name: "Zulu machine", online: true })).toEqual([
    [OTHER_MACHINE.ip],
  ]);
});

test("of two machines with one device name, one writes @devsite-node", async () => {
  expect(await nodeBesideVoter({ name: OTHER_MACHINE.name, online: true })).toEqual([
    [OTHER_MACHINE.ip],
  ]);
});

test("a machine that Tailscale marks offline still votes when its node answers @devsite-node", async () => {
  expect(await nodeBesideVoter({ name: "Alpha machine", online: false })).toEqual([]);
});

test("a program on the main machine's port that is no node does not count as a main machine that answers @devsite-node", async () => {
  const api = fakeSplitDnsApi([THIS_MACHINE.ip]);
  const peerPort = await freePort();
  const other = createServer((_req, res) => res.end("hello"));
  await new Promise<void>((r) => other.listen(peerPort, THIS_MACHINE.ip, r));
  await startTestNode(undefined, {
    peerPort,
    env: {
      DEVSITE_TAILSCALE_API: api.url,
      DEVSITE_HEARTBEAT_MS: String(HEARTBEAT_MS),
      DEVSITE_FAKE_SECURITY: keychain(SECRET),
      ...(await serving(OTHER_MACHINE.ip)),
    },
    tailnet: { status: statusJson(OTHER_MACHINE, [THIS_MACHINE]) },
  });
  await until(routeIs(api, OTHER_MACHINE.ip), 5000).finally(() => {
    other.closeAllConnections();
    other.close();
  });
});

// The machine that would take over, with one part of its setup missing.
for (const [title, serves] of [
  ["whose dnsmasq gives no answer", { dns: null }],
  ["whose DNS answers another address", { dns: "100.90.9.9" }],
  ["whose Caddy accepts no connection", { caddy: false }],
] as const) {
  test(`a machine ${title} does not take over, so the route stays @devsite-node`, async () => {
    const { api, here, there } = await startMachines(
      [THIS_MACHINE.ip],
      {},
      { thereServes: serves },
    );
    await Bun.sleep(3 * HEARTBEAT_MS);
    expect((await routeOf(there)).role).toBe("follower");
    await here.stop();
    await Bun.sleep(6 * HEARTBEAT_MS);
    expect(api.state.writes).toEqual([]);
  });
}

test("with no route, a machine that cannot serve .internal names leaves it, and a later machine that can writes it @devsite-node", async () => {
  const { api } = await startMachines(
    null,
    {},
    { hereEnv: await serving(THIS_MACHINE.ip, { dns: null }) },
  );
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([[OTHER_MACHINE.ip]]);
});
