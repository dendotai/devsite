// devsite's own dnsmasq (ADR 0003), as `uninstall` removes it: one root dnsmasq under devsite's LaunchDaemon. devsite.app's setup writes and loads it (apps/macos/Sources/DevsiteSetup/DnsmasqSteps.swift). A dnsmasq the user runs is never changed.
import { existsSync } from "node:fs";
import { dirname, join } from "node:path";
import type { CliContext } from "./context";
import { exec, type RootCommand } from "./io";
import { systemPath } from "./paths";

const LABEL = "ai.den.devsite.dnsmasq";

// devsite's root-owned dnsmasq files.
export function dnsmasqPaths(ctx: CliContext) {
  const dir = systemPath(ctx.env, "Library", "Application Support", "devsite");
  return {
    conf: join(dir, "dnsmasq.conf"),
    watcher: join(dir, "dnsmasq-watcher.zsh"),
    plist: systemPath(ctx.env, "Library", "LaunchDaemons", `${LABEL}.plist`),
  };
}

// `launchctl print` reads the system domain without root: exit 0 loaded, 113 not.
function isLoaded(ctx: CliContext): boolean {
  return exec("launchctl", ["print", `system/${LABEL}`], ctx, true).status === 0;
}

// launchctl bootout returns before launchd has removed the job, and a bootstrap right after fails with "5: Input/output error", so the shell waits until the job is gone.
const UNLOAD_TRIES = 50;
function waitUntilUnloaded(): RootCommand {
  return Object.assign(
    [
      "sh",
      "-c",
      `i=0; while launchctl print system/${LABEL} >/dev/null 2>&1; do i=$((i+1)); [ $i -ge ${UNLOAD_TRIES} ] && exit 1; sleep 0.1; done`,
    ],
    { shown: `wait up to ${UNLOAD_TRIES / 10} s until launchd drops devsite's dnsmasq` },
  );
}

// The root commands that stop devsite's dnsmasq and delete its files; null when none of them is left. A user's own dnsmasq is never touched (ADR 0003).
export function removeDnsmasqCommands(ctx: CliContext): RootCommand[] | null {
  const { conf, plist } = dnsmasqPaths(ctx);
  const dir = dirname(conf);
  const loaded = isLoaded(ctx);
  if (!loaded && !existsSync(plist) && !existsSync(dir)) return null;
  return [
    ...(loaded ? [["launchctl", "bootout", `system/${LABEL}`], waitUntilUnloaded()] : []),
    ["rm", "-f", plist],
    ["rm", "-rf", dir],
  ];
}
