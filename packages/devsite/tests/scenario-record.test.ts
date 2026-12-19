import { expect, test } from "bun:test";
import { mkdtempSync, readFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { recordScenario } from "./helpers";

const run = (out: string) => `$ devsite doctor\n${out}\n(exit 0)`;
const scratchFile = () => join(mkdtempSync(join(tmpdir(), "devsite-scenarios-")), "scenarios.md");

test("a run whose output an earlier record shows adds its title to that record", () => {
  const file = scratchFile();
  recordScenario(
    file,
    "a.test.ts: a set-up machine",
    run("✓ the devsite node answers on 127.0.0.1:47380 — devsite 0.0.0, pid 101"),
  );
  recordScenario(file, "a.test.ts: a red Caddy", run("✗ Caddy's admin API answers"));
  recordScenario(
    file,
    "b.test.ts: a user dnsmasq",
    run("✓ the devsite node answers on 127.0.0.1:47380 — devsite 0.0.0, pid 202"),
  );
  recordScenario(
    file,
    "c.test.ts: a tailscale on PATH",
    run("✓ the devsite node answers on 127.0.0.1:47380 — devsite 0.0.0, pid 303"),
  );
  expect(readFileSync(file, "utf8")).toBe(
    [
      "## a.test.ts: a set-up machine",
      "",
      "The same output in:",
      "- b.test.ts: a user dnsmasq",
      "- c.test.ts: a tailscale on PATH",
      "",
      "```text",
      run("✓ the devsite node answers on 127.0.0.1:47380 — devsite 0.0.0, pid 101"),
      "```",
      "## a.test.ts: a red Caddy",
      "",
      "```text",
      run("✗ Caddy's admin API answers"),
      "```",
      "",
    ].join("\n"),
  );
});

test("a test that prints one output twice keeps one record with no list", () => {
  const file = scratchFile();
  recordScenario(file, "a.test.ts: init twice", run("Nothing to do"));
  recordScenario(file, "a.test.ts: init twice", run("Nothing to do"));
  expect(readFileSync(file, "utf8")).toBe(
    ["## a.test.ts: init twice", "", "```text", run("Nothing to do"), "```", ""].join("\n"),
  );
});

test("runs that differ only in the pid of a process other than the node keep two records", () => {
  const file = scratchFile();
  recordScenario(file, "a.test.ts: Caddy run by hand", run("Caddy runs, pid 4242"));
  recordScenario(file, "b.test.ts: Caddy run by launchd", run("Caddy runs, pid 4343"));
  expect(readFileSync(file, "utf8")).not.toContain("The same output in:");
});
