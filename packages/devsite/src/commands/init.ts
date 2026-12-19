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

// devsite.app is built for Apple Silicon (`build.sh --arch arm64`) and macOS 13 (`LSMinimumSystemVersion`): on another machine it would install and not start. An answer init cannot read stops nothing.
function refuseUnsupportedMachine(ctx: CliContext): boolean {
  const arm = ctx.runCommand("/usr/sbin/sysctl", ["-n", "hw.optional.arm64"], { capture: true });
  // An Intel machine has no hw.optional.arm64, so sysctl fails there.
  const intel = arm.error === undefined && (arm.status !== 0 || arm.stdout.trim() === "0");
  const version = ctx.runCommand("/usr/bin/sw_vers", ["-productVersion"], { capture: true });
  const shown = version.stdout.trim();
  const major = Number(shown.split(".")[0]);
  const old = version.status === 0 && shown !== "" && Number.isInteger(major) && major < 13;
  if (!intel && !old) return false;
  const reason = intel ? "this machine has an Intel chip" : `this machine runs macOS ${shown}`;
  ctx.stderr.write(`devsite.app needs Apple Silicon and macOS 13 or later; ${reason}.\n`);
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
  if (refuseRoot(ctx) || refuseUnsupportedMachine(ctx)) return 1;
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
