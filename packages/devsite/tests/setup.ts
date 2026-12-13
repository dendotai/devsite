// bunfig.toml preloads this module before every suite (and helpers.ts imports it), so the overrides hold in full runs, filtered runs, and watch mode alike. Unconditional on purpose: an inherited shell value would be the developer's real setup.
import { afterAll } from "bun:test";
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";

// Every temp folder of the run, the tests' and devsite's own, lands in one folder deleted after the last suite, so no run leaves any behind. tmpdir() reads TMPDIR on each call.
const run = mkdtempSync(join(tmpdir(), "devsite-run-"));
process.env.TMPDIR = run;
afterAll(() => rmSync(run, { recursive: true, force: true }));

// devsite's files (settings, state, logs) hang from this home, so no test reads or writes the developer's real ones. Suites that need their own re-point it per test.
process.env.DEVSITE_USER_HOME = mkdtempSync(join(tmpdir(), "devsite-home-default-"));

// init downloads devsite.app from the newest release; a closed port keeps every suite off GitHub. Suites that serve a release re-point the var per test.
process.env.DEVSITE_RELEASE_URL = "http://127.0.0.1:9";

// init reads Caddy's admin API; a closed port keeps every suite off this machine's real Caddy. Suites that serve a mock re-point the var per test.
process.env.DEVSITE_CADDY_ADMIN = "http://127.0.0.1:9";

// The clients call the node; a closed port keeps every suite off this machine's real node. Suites that start a test node re-point the var per test.
process.env.DEVSITE_NODE = "http://127.0.0.1:9";

// The node asks Tailscale for the tailnet; this stand-in answers from a folder each test fills, and an empty one means no tailnet, so no suite binds this machine's real Tailscale IP.
process.env.DEVSITE_TAILSCALE = join(import.meta.dir, "bin", "tailscale");
process.env.DEVSITE_FAKE_TAILSCALE = mkdtempSync(join(tmpdir(), "devsite-tailnet-none-"));

// A node tries a taken peer port again at each refresh; a short one lets a test see it take the port once freed.
process.env.DEVSITE_TAILNET_REFRESH_MS = "200";

// The node reads the Tailscale OAuth client secret from the login Keychain; this stand-in answers from a folder a test fills, and an empty one means no secret. The closed port keeps every suite off Tailscale's real API.
process.env.DEVSITE_SECURITY = join(import.meta.dir, "bin", "security");
process.env.DEVSITE_FAKE_SECURITY = mkdtempSync(join(tmpdir(), "devsite-keychain-none-"));
process.env.DEVSITE_TAILSCALE_API = "http://127.0.0.1:9";

// The node hears macOS sleep from a listener process; this stand-in prints what a test writes, so no suite starts the real one or hears this machine sleep.
process.env.DEVSITE_SLEEP_LISTENER = join(import.meta.dir, "bin", "sleep-listener");
process.env.DEVSITE_FAKE_SLEEP = mkdtempSync(join(tmpdir(), "devsite-sleep-none-"));

// The node watches Homebrew's opt directory and repairs Caddy and dnsmasq after an upgrade; an empty prefix keeps every suite off this machine's real Homebrew, firewall, and services.
process.env.DEVSITE_BREW_PREFIX = mkdtempSync(join(tmpdir(), "devsite-brew-none-"));

// Before a node takes the route it asks this machine's dnsmasq and Caddy; closed ports keep every suite off the real ones. Suites that need a machine that serves names re-point both (tests/serving.ts).
process.env.DEVSITE_DNSMASQ_AT = "127.0.0.1:9";
process.env.DEVSITE_CADDY_AT = "127.0.0.1:9";
