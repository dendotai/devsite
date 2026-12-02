// Which Mac writes the split DNS route (#110): the secret, the vote among the nodes that answer, and the setup a Mac needs to serve .internal names.
import { expect, setDefaultTimeout, test } from "bun:test";
import { writeFileSync } from "node:fs";
import { createServer } from "node:http";
import { join } from "node:path";
import { startTestNode, useNodes } from "./node-helpers";
import { serving } from "./serving";
import { fakeSplitDnsApi, SECRET } from "./split-dns-api";
import { HEARTBEAT_MS, keychain, routeIs, routeOf, startMacs, until } from "./takeover-helpers";
import { freePort, OTHER_MAC, statusJson, THIS_MAC } from "./two-macs";

useNodes();
// Each test waits through several heartbeat intervals.
setDefaultTimeout(15_000);

test("a Mac with no secret in its Keychain never writes the route; the Mac that has one takes it over", async () => {
  const { api } = await startMacs(null, { there: null });
  await until(routeIs(api, THIS_MAC.ip), 5000);
  expect(api.state.writes).toEqual([[THIS_MAC.ip]]);
});

test("a node reads a replaced secret at once when init asks it for the route", async () => {
  const dir = keychain(SECRET);
  const { here } = await startMacs([THIS_MAC.ip], {}, { hereEnv: { DEVSITE_FAKE_SECURITY: dir } });
  await Bun.sleep(3 * HEARTBEAT_MS);
  expect((await routeOf(here)).role).toBe("main");
  writeFileSync(join(dir, "secret"), "tskey-client-k999CNTRL-wrong");
  const res = await fetch(`${here.url}/route`, { method: "POST" });
  expect(await res.json()).toEqual({ role: "unknown", why: "Tailscale's API gave no answer" });
});

test("a Mac whose secret Tailscale refuses does not hold up the takeover of another", async () => {
  // The other Mac sorts first; its secret is refused.
  const { api } = await startMacs(null, { there: "tskey-client-k999CNTRL-wrong" });
  await until(routeIs(api, THIS_MAC.ip), 5000);
  api.state.route = ["100.90.9.9"];
  await until(routeIs(api, THIS_MAC.ip), 14_000);
});

// Two loopback addresses allow one real node and one more voter, so the other voter is a server that answers as a node holding a secret does.
async function nodeBesideVoter(voter: { name: string; online: boolean }) {
  const api = fakeSplitDnsApi(null);
  const peerPort = await freePort();
  const other = createServer((_req, res) => {
    res.writeHead(200, { "devsite-protocol": "1", "content-type": "application/json" });
    res.end(JSON.stringify({ routeWriter: true }));
  });
  await new Promise<void>((r) => other.listen(peerPort, THIS_MAC.ip, r));
  const status = statusJson(OTHER_MAC, [{ ip: THIS_MAC.ip, name: voter.name }]);
  for (const p of Object.values(status.Peer)) p.Online = voter.online;
  await startTestNode(undefined, {
    peerPort,
    env: {
      DEVSITE_TAILSCALE_API: api.url,
      DEVSITE_HEARTBEAT_MS: String(HEARTBEAT_MS),
      DEVSITE_FAKE_SECURITY: keychain(SECRET),
      ...(await serving(OTHER_MAC.ip)),
    },
    tailnet: { status },
  });
  await Bun.sleep(4 * HEARTBEAT_MS);
  other.closeAllConnections();
  other.close();
  return api.state.writes;
}

test("of the nodes that answer, only the Mac whose device name sorts first writes", async () => {
  expect(await nodeBesideVoter({ name: "Alpha Mac", online: true })).toEqual([]);
  expect(await nodeBesideVoter({ name: "Zulu Mac", online: true })).toEqual([[OTHER_MAC.ip]]);
});

test("of two Macs with one device name, one writes", async () => {
  expect(await nodeBesideVoter({ name: OTHER_MAC.name, online: true })).toEqual([[OTHER_MAC.ip]]);
});

test("a Mac that Tailscale marks offline still votes when its node answers", async () => {
  expect(await nodeBesideVoter({ name: "Alpha Mac", online: false })).toEqual([]);
});

test("a program on the main Mac's port that is no node does not count as a main Mac that answers", async () => {
  const api = fakeSplitDnsApi([THIS_MAC.ip]);
  const peerPort = await freePort();
  const other = createServer((_req, res) => res.end("hello"));
  await new Promise<void>((r) => other.listen(peerPort, THIS_MAC.ip, r));
  await startTestNode(undefined, {
    peerPort,
    env: {
      DEVSITE_TAILSCALE_API: api.url,
      DEVSITE_HEARTBEAT_MS: String(HEARTBEAT_MS),
      DEVSITE_FAKE_SECURITY: keychain(SECRET),
      ...(await serving(OTHER_MAC.ip)),
    },
    tailnet: { status: statusJson(OTHER_MAC, [THIS_MAC]) },
  });
  await until(routeIs(api, OTHER_MAC.ip), 5000).finally(() => {
    other.closeAllConnections();
    other.close();
  });
});

// The Mac that would take over, with one part of its setup missing.
for (const [title, serves] of [
  ["whose dnsmasq gives no answer", { dns: null }],
  ["whose DNS answers another address", { dns: "100.90.9.9" }],
  ["whose Caddy accepts no connection", { caddy: false }],
] as const) {
  test(`a Mac ${title} does not take over, so the route stays`, async () => {
    const { api, here, there } = await startMacs([THIS_MAC.ip], {}, { thereServes: serves });
    await Bun.sleep(3 * HEARTBEAT_MS);
    expect((await routeOf(there)).role).toBe("follower");
    await here.stop();
    await Bun.sleep(6 * HEARTBEAT_MS);
    expect(api.state.writes).toEqual([]);
  });
}

test("with no route, a Mac that cannot serve .internal names leaves it, and a later Mac that can writes it", async () => {
  const { api } = await startMacs(null, {}, { hereEnv: await serving(THIS_MAC.ip, { dns: null }) });
  await Bun.sleep(4 * HEARTBEAT_MS);
  expect(api.state.writes).toEqual([[OTHER_MAC.ip]]);
});
