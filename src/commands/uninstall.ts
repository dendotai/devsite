// devsite uninstall — removes devsite's own files from this Mac, then asks before it removes devsite's part of the Caddy config.
import { copyFileSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname } from "node:path";
import { adminBase } from "../caddy-admin";
import { applyOp, formatLike, readJsonConfig, removalOps } from "../caddy-json";
import { type CliContext, processContext } from "../context";
import { dnsmasqPaths, removeDnsmasqCommands } from "../dnsmasq";
import { findCaddy } from "../install";
import { BOLD, DIM, GREEN, type Paint, painter } from "../io";
import { deleteSecret, hasSecret, SECRET_ITEM_DESCRIPTION } from "../keychain";
import { nodeInstalled, nodePlistPath, uninstallNode } from "../node/install";
import { nodeLog, supportDir } from "../paths";
import { readSettings } from "../settings";
import { confirm, printSteps, runInTerminal, runSteps, type Step, sortSteps } from "../steps";
import {
  type Change,
  caddyfileBackups,
  caddyfileWithoutDevsite,
  paintDiff,
  readLiveConfig,
  refuseRoot,
  reloadCommand,
  removingTmpFiles,
  sendOps,
  unifiedDiff,
  writeTmp,
} from "./init";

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

// The steps that remove devsite's part of the Caddy config, and the diff of the config file they change. firstBackup: Caddyfile.pre-devsite, when init saved one.
type CaddyPlan = { steps: Step[]; changes: Change[]; firstBackup: string | null };

// Planned before devsite's own files go, because the settings that say where Caddy's config is go with them. null: the Caddy config holds nothing of devsite's; a string: why uninstall cannot read it.
async function planCaddy(ctx: CliContext): Promise<CaddyPlan | string | null> {
  const read = readSettings(ctx);
  if (!read.ok) return read.error;
  const { settings } = read;
  const install = findCaddy(settings, ctx);
  if (install.kind === "unknown") return null;
  const asRoot = install.user === "root";
  const manual = settings.caddy.reload === "manual";
  const steps: Step[] = [];
  const changes: Change[] = [];
  let firstBackup: string | null = null;
  const userFile = install.config;

  if (install.configKind === "api") {
    const live = await readLiveConfig();
    if (live === undefined) {
      return `Caddy's admin API at ${adminBase()} does not answer, so uninstall cannot read devsite's objects in Caddy's live config. Start Caddy, then run bunx devsite uninstall again.`;
    }
    const ops = removalOps(live);
    if (ops.length === 0) return null;
    if (manual) {
      for (const op of ops) {
        steps.push({
          text: `${op.planLine.replace(/^deletes/, "delete")} yourself`,
          details: ["caddy.reload is manual in your devsite settings, so uninstall does not do it"],
          handedToUser: ["curl", "-X", "DELETE", `${adminBase()}${op.path}`],
        });
      }
    } else {
      steps.push({
        text: "delete devsite's objects from Caddy through its admin API",
        details: ops.map((o) => o.planLine),
        run: () => sendOps(ops),
      });
    }
    return { steps, changes, firstBackup };
  }

  if (userFile === null || !existsSync(userFile)) return null;
  const devsiteDir = install.configKind === "caddyfile" ? install.devsiteDir : null;
  let text: string;
  let next: string;
  let details: string[] = [];
  if (install.configKind === "caddyfile") {
    text = readFileSync(userFile, "utf8");
    const first = caddyfileBackups(userFile).first;
    firstBackup = existsSync(first) ? first : null;
    next = caddyfileWithoutDevsite(text, firstBackup && readFileSync(firstBackup, "utf8"));
  } else {
    const file = readJsonConfig(userFile);
    if (file === null) return null;
    const ops = removalOps(file.config);
    text = file.text;
    next = ops.length === 0 ? text : formatLike(text, ops.reduce<unknown>(applyOp, file.config));
    details = ops.map((o) => o.planLine);
  }
  if (next !== text) changes.push({ rel: basename(userFile), abs: userFile, next });
  const dirGoes = devsiteDir !== null && existsSync(devsiteDir);
  if (changes.length === 0 && !dirGoes) return null;

  const { last } = caddyfileBackups(userFile);
  if (changes.length > 0) {
    const text = `delete devsite's part of ${userFile}, as the diff below shows`;
    steps.push(
      asRoot
        ? {
            text,
            details,
            root: [
              ["cp", userFile, last],
              ["cp", writeTmp(next), userFile],
            ],
          }
        : {
            text,
            details,
            run: async () => {
              copyFileSync(userFile, last);
              writeFileSync(userFile, next);
            },
          },
    );
  }
  if (dirGoes) {
    const text = "delete devsite.d: devsite's route to the node and its LAN guard snippet";
    steps.push(
      asRoot
        ? { text, details: [devsiteDir], root: [["rm", "-rf", devsiteDir]] }
        : {
            text,
            details: [devsiteDir],
            run: async () => rmSync(devsiteDir, { recursive: true, force: true }),
          },
    );
  }
  // A Caddy that does not run reads the files at its next start.
  if (install.running !== null) {
    const reload = reloadCommand(install, userFile);
    const text = "reload Caddy, so it stops serving devsite's route";
    if (manual) {
      steps.push({
        text: "reload Caddy yourself, so it stops serving devsite's route",
        details: [
          "caddy.reload is manual in your devsite settings, so uninstall does not reload it",
        ],
        handedToUser: reload,
      });
    } else if (asRoot) {
      steps.push({ text, root: [reload] });
    } else {
      steps.push({ text, run: async () => runInTerminal("caddy", reload.slice(1), ctx) });
    }
  }
  return { steps: sortSteps(steps), changes, firstBackup };
}

function printCaddyPlan(caddy: CaddyPlan, paint: Paint, ctx: CliContext) {
  printSteps("Your Caddy config", caddy.steps, paint, ctx);
  if (caddy.changes.length > 0) {
    ctx.stdout.write(`\n${paint(BOLD, "The diff")}\n\n`);
    ctx.stdout.write(
      `${paintDiff(caddy.changes.map((c) => unifiedDiff(c, ctx)).join(""), paint)}\n`,
    );
  }
}

export function uninstall(ctx: CliContext = processContext()): Promise<number> {
  return removingTmpFiles(() => runUninstall(ctx));
}

async function runUninstall(ctx: CliContext): Promise<number> {
  if (refuseRoot("uninstall", ctx)) return 1;
  const paint = painter(ctx.stdout, ctx);
  ctx.stdout.write(`${paint(BOLD, "devsite uninstall")}\n`);
  const steps = planSteps(ctx);
  const caddy = await planCaddy(ctx);
  if (steps.length === 0 && caddy === null) {
    ctx.stdout.write(`\n${paint(GREEN, "Nothing to remove: devsite has no files on this Mac.")}\n`);
    return 0;
  }
  if (!ctx.stdin.isTTY) {
    if (steps.length > 0) printSteps("Plan", steps, paint, ctx);
    if (typeof caddy === "object" && caddy !== null) printCaddyPlan(caddy, paint, ctx);
    ctx.stderr.write(
      "stdin is not a TTY — cannot ask for confirmation; nothing changed. " +
        "Run `bunx devsite uninstall` in a terminal.\n",
    );
    return 1;
  }
  if (steps.length > 0) {
    printSteps("Plan", steps, paint, ctx);
    if (!(await confirm(`\n${paint(BOLD, "Remove devsite from this Mac? [Y/n]")} `, ctx))) {
      ctx.stderr.write("Stopped — nothing changed.\n");
      return 1;
    }
    await runSteps(steps, paint, ctx);
    ctx.stdout.write(`\n${paint(GREEN, "devsite's own files are removed from this Mac.")}\n`);
  }
  if (typeof caddy === "string") {
    ctx.stderr.write(`\n${caddy}\nuninstall leaves your Caddy config as it is.\n`);
    if (steps.length === 0) return 1;
  } else if (caddy !== null) {
    printCaddyPlan(caddy, paint, ctx);
    if (
      await confirm(`\n${paint(BOLD, "Remove devsite's part of your Caddy config? [Y/n]")} `, ctx)
    ) {
      await runSteps(caddy.steps, paint, ctx);
      ctx.stdout.write(`\n${paint(GREEN, "devsite's part of your Caddy config is removed.")}\n`);
    } else {
      ctx.stdout.write("Your Caddy config stays as it is.\n");
    }
    if (caddy.firstBackup !== null) {
      ctx.stdout.write(
        `${paint(DIM, `${caddy.firstBackup} holds your Caddyfile from before devsite's first run. uninstall does not restore it, because that would undo your later edits: copy any default_bind line init deleted back from it.`)}\n`,
      );
    }
  }
  ctx.stdout.write(
    `${paint(DIM, "The CA trust, Caddy and dnsmasq from Homebrew, and the split DNS route stay. The README's section on undoing devsite lists how to remove them.")}\n`,
  );
  return 0;
}
