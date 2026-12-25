import { defineConfig } from "vitest/config";
import { unitTests } from "../../checks/tests/unit-tests.ts";

const shared = unitTests({
  source: ["src/**/*.{mjs,ts}"],
  exceptions: {
    "src/cli.ts": { reason: "connects parts", test: "tests/cli.test.ts", lines: 1 },
  },
});

export default defineConfig({
  test: {
    ...shared,
    include: ["tests/**/*.test.ts"],
    // Before each test file: no test reaches this machine's Caddy, dnsmasq, Tailscale, Keychain, Homebrew or devsite node.
    setupFiles: [...shared.setupFiles, "./tests/setup.ts"],
  },
});
