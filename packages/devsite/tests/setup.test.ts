// tests/setup.ts keeps every test off the programs this machine really runs. Each test here fails when one of its guards is gone, because a suite without it could change the developer's running setup.
import { spawnSync } from "node:child_process";
import { readdirSync } from "node:fs";
import { connect } from "node:net";
import { tmpdir } from "node:os";
import { expect, test } from "vitest";
import { callNode } from "../src/client.mjs";

const PROGRAMS_AT = {
  "the devsite node": "DEVSITE_NODE",
  "the release server": "DEVSITE_RELEASE_URL",
  "Caddy's admin API": "DEVSITE_CADDY_ADMIN",
  Caddy: "DEVSITE_CADDY_AT",
  dnsmasq: "DEVSITE_DNSMASQ_AT",
  "Tailscale's API": "DEVSITE_TAILSCALE_API",
};

// The error code of a connection to `host:port` or to a URL.
function connectionError(at: string) {
  const { hostname, port } = new URL(at.includes("://") ? at : `http://${at}`);
  return new Promise((resolve) => {
    const socket = connect(Number(port), hostname);
    socket.once("connect", () => {
      socket.destroy();
      resolve("it answers");
    });
    socket.once("error", (e: NodeJS.ErrnoException) => resolve(e.code));
  });
}

test.each(Object.entries(PROGRAMS_AT))(
  "no test reaches %s: %s is a closed port",
  async (_, name) => {
    expect(process.env[name]).toMatch(/^(http:\/\/)?127\.0\.0\.1:9$/);
    expect(await connectionError(process.env[name] as string)).toBe("ECONNREFUSED");
  },
);

test.each([
  ["Tailscale", "DEVSITE_TAILSCALE"],
  ["the Keychain", "DEVSITE_SECURITY"],
])("no test reaches %s: the program in %s fails and prints nothing", (_, name) => {
  const { status, stdout } = spawnSync(process.env[name] as string, ["status"], {
    encoding: "utf8",
  });
  expect({ status, stdout }).toEqual({ status: 1, stdout: "" });
});

test.each([
  ["Homebrew", "DEVSITE_BREW_PREFIX"],
  ["devsite's own files", "DEVSITE_USER_HOME"],
])("no test reaches %s: %s is an empty directory of this run", (_, name) => {
  const dir = process.env[name] as string;
  expect(dir.startsWith(`${tmpdir()}/`)).toBe(true);
  expect(tmpdir()).toContain("/vitest-run-");
  expect(readdirSync(dir)).toEqual([]);
});

test("the package's own client reads the guard", async () => {
  await expect(callNode("/status")).rejects.toThrow("fetch failed");
});

test("a program that a test starts gets the guards too", () => {
  const print = "process.stdout.write(process.env.DEVSITE_NODE)";
  const { stdout } = spawnSync(process.execPath, ["-e", print], { encoding: "utf8" });
  expect(stdout).toBe(process.env.DEVSITE_NODE);
});
