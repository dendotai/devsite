/**
 * devsite init — sets up this machine once for every project's dev URLs (ADR 0007): installs devsite.app when it is missing or older than the newest release, then runs the app's `setup` in this terminal, with init's flags.
 *
 * Run it as yourself, from any folder; a run as root is refused:
 *   bunx devsite init            # apply
 *   bunx devsite init --dry-run  # print the plan; touch nothing
 */
import { existsSync } from "node:fs";
import { type CliContext, processContext } from "../context";
import { appNode, installApp, releaseToInstall, runAppCommand, userId } from "../devsite-app";

// As root, the app would be installed root-owned, and the app's setup refuses root too.
function refuseRoot(ctx: CliContext): boolean {
  // DEVSITE_UID lets tests take the root path without being root.
  if (userId(ctx) !== 0) return false;
  ctx.stderr.write(
    "devsite init is running as root.\n" +
      "Run it as yourself, without sudo — it calls sudo itself for the steps that need it:\n" +
      "  bunx devsite init\n",
  );
  return true;
}

type InitOptions = { dryRun: boolean; ca?: string; tailscaleSecret?: string; peerPort?: string };

// The flags of devsite.app's `setup`, which are init's own.
function setupArgs({ dryRun, ca, tailscaleSecret, peerPort }: InitOptions): string[] {
  return [
    ...(dryRun ? ["--dry-run"] : []),
    ...(ca === undefined ? [] : ["--ca", ca]),
    ...(tailscaleSecret === undefined ? [] : ["--tailscale-secret", tailscaleSecret]),
    ...(peerPort === undefined ? [] : ["--peer-port", peerPort]),
  ];
}

// init installs devsite.app when it is missing or older than the newest release, then runs the app's `setup` in this terminal, with init's flags (ADR 0007). --dry-run installs nothing: it names the app it would install, then runs the installed app's `setup --dry-run`.
export async function init(opts: InitOptions, ctx: CliContext = processContext()): Promise<number> {
  if (refuseRoot(ctx)) return 1;
  if (opts.dryRun) {
    const release = await releaseToInstall(ctx);
    if (release !== null) {
      ctx.stdout.write(
        `--dry-run: would install devsite.app ${release.version} in /Applications.\n`,
      );
    }
    if (!existsSync(appNode(ctx))) return 0;
  } else {
    await installApp(ctx);
  }
  return runAppCommand(["setup", ...setupArgs(opts)], ctx);
}
