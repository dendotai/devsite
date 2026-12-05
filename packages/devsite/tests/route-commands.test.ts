// `devsite read-route` and `devsite delete-route` of devsite.app's binary (#180), which `uninstall` runs, because only that binary reads the Tailscale secret with no prompt. The binary is the Swift node's, so the suite runs on macOS only.
import { expect, test } from "bun:test";
import { spawn } from "node:child_process";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { SWIFT_NODE } from "./node-helpers";
import { fakeSplitDnsApi, type Route, SECRET } from "./split-dns-api";

const binary = process.env.DEVSITE_TEST_NODE || SWIFT_NODE;

// secret: what the stand-in Keychain holds, null for none.
function routeCommand(command: string, api: string, secret: string | null = SECRET) {
  const keychain = mkdtempSync(join(tmpdir(), "devsite-keychain-"));
  if (secret !== null) writeFileSync(join(keychain, "secret"), secret);
  const child = spawn(binary, [command], {
    env: { ...process.env, DEVSITE_FAKE_SECURITY: keychain, DEVSITE_TAILSCALE_API: api },
  });
  let stdout = "";
  child.stdout.on("data", (d) => {
    stdout += d;
  });
  return new Promise<{ status: number | null; stdout: string }>((resolve) =>
    child.on("close", (status) => resolve({ status, stdout })),
  );
}

const onMacOS = test.skipIf(process.platform !== "darwin");

onMacOS("read-route prints the route's nameservers, one per line @devsite-node", async () => {
  const api = fakeSplitDnsApi(["100.64.0.1", "100.64.0.2"]);
  expect(await routeCommand("read-route", api.url)).toEqual({
    status: 0,
    stdout: "100.64.0.1\n100.64.0.2\n",
  });
});

onMacOS("read-route prints nothing for no route @devsite-node", async () => {
  const api = fakeSplitDnsApi(null as Route);
  expect(await routeCommand("read-route", api.url)).toEqual({ status: 0, stdout: "" });
});

onMacOS("delete-route clears the route @devsite-node", async () => {
  const api = fakeSplitDnsApi(["100.64.0.1"]);
  expect((await routeCommand("delete-route", api.url)).status).toBe(0);
  expect(api.state.route).toBeNull();
  expect(api.state.clears).toBe(1);
});

onMacOS("with no secret, both commands exit 1 and call no API @devsite-node", async () => {
  const api = fakeSplitDnsApi(["100.64.0.1"]);
  expect((await routeCommand("read-route", api.url, null)).status).toBe(1);
  expect((await routeCommand("delete-route", api.url, null)).status).toBe(1);
  expect(api.state.reads).toBe(0);
  expect(api.state.route).toEqual(["100.64.0.1"]);
});

onMacOS("when Tailscale's API gives no answer, both commands exit 1 @devsite-node", async () => {
  const api = fakeSplitDnsApi(["100.64.0.1"]);
  api.state.down = true;
  expect((await routeCommand("read-route", api.url)).status).toBe(1);
  expect((await routeCommand("delete-route", api.url)).status).toBe(1);
});
