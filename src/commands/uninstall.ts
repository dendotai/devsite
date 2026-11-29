// devsite uninstall — removes devsite's own files from this Mac.
import { existsSync, rmSync } from "node:fs";
import { dirname } from "node:path";
import { type CliContext, processContext } from "../context";
import { dnsmasqPaths, removeDnsmasqCommands } from "../dnsmasq";
import { BOLD, DIM, GREEN, painter } from "../io";
import { deleteSecret, hasSecret, SECRET_ITEM_DESCRIPTION } from "../keychain";
import { nodeInstalled, nodePlistPath, uninstallNode } from "../node/install";
import { nodeLog, supportDir } from "../paths";
import { confirm, printSteps, runSteps, type Step, sortSteps } from "../steps";
import { refuseRoot } from "./init";

function planSteps(ctx: CliContext): Step[] {
  const steps: Step[] = [];
  if (nodeInstalled(ctx)) {
    steps.push({
      text: "stop the node and remove its LaunchAgent",
      details: [nodePlistPath(ctx)],
      run: () => uninstallNode(ctx),
    });
  }
  const homeDirs = [supportDir(ctx.env), dirname(nodeLog(ctx.env))].filter((d) => existsSync(d));
  if (homeDirs.length > 0) {
    steps.push({
      text: "remove devsite's files in your home folder: its program, state, settings and log",
      details: homeDirs,
      run: async () => {
        for (const d of homeDirs) rmSync(d, { recursive: true, force: true });
      },
    });
  }
  const dnsmasq = removeDnsmasqCommands(ctx);
  if (dnsmasq !== null) {
    const { conf, plist } = dnsmasqPaths(ctx);
    steps.push({
      text: "stop devsite's dnsmasq and remove its LaunchDaemon and root files",
      details: [plist, dirname(conf)],
      root: dnsmasq,
    });
  }
  if (hasSecret(ctx)) {
    steps.push({
      text: "delete the Tailscale OAuth client secret from the login Keychain",
      details: [SECRET_ITEM_DESCRIPTION],
      afterRoot: async () => {
        if (!deleteSecret(ctx)) {
          throw new Error("`security` could not delete the secret from the login Keychain");
        }
      },
    });
  }
  return sortSteps(steps);
}

export async function uninstall(ctx: CliContext = processContext()): Promise<number> {
  if (refuseRoot("uninstall", ctx)) return 1;
  const paint = painter(ctx.stdout, ctx);
  ctx.stdout.write(`${paint(BOLD, "devsite uninstall")}\n`);
  const steps = planSteps(ctx);
  if (steps.length === 0) {
    ctx.stdout.write(`\n${paint(GREEN, "Nothing to remove: devsite has no files on this Mac.")}\n`);
    return 0;
  }
  printSteps("Plan", steps, paint, ctx);
  if (!ctx.stdin.isTTY) {
    ctx.stderr.write(
      "stdin is not a TTY — cannot ask for confirmation; nothing changed. " +
        "Run `bunx devsite uninstall` in a terminal.\n",
    );
    return 1;
  }
  if (!(await confirm(`\n${paint(BOLD, "Remove devsite from this Mac? [Y/n]")} `, ctx))) {
    ctx.stderr.write("Stopped — nothing changed.\n");
    return 1;
  }
  await runSteps(steps, paint, ctx);
  ctx.stdout.write(`\n${paint(GREEN, "devsite's own files are removed from this Mac.")}\n`);
  ctx.stdout.write(
    `${paint(DIM, "Your Caddy config, the CA trust, Caddy and dnsmasq from Homebrew, and the split DNS route stay. The README's section on undoing devsite lists how to remove them.")}\n`,
  );
  return 0;
}
