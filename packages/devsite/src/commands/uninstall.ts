// devsite uninstall — removes devsite's own files from this machine, then asks before it changes the Caddy config or a thing the user or other machines also use.
import { copyFileSync, existsSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { adminBase } from "../caddy-admin";
import { applyOp, formatLike, readJsonConfig, removalOps } from "../caddy-json";
import { type CliContext, processContext } from "../context";
import {
  appNode,
  appPath,
  launchAgentPlist,
  nodeInstalled,
  readNode,
  readPeers,
  uninstallNode,
} from "../devsite-app";
import { dnsmasqPaths, removeDnsmasqCommands } from "../dnsmasq";
import { brewPrefix, brewService, type CaddyInstall, findCaddy } from "../install";
import { BOLD, DIM, exec, GREEN, type Paint, painter } from "../io";
import {
  deleteSecret,
  hasSecret,
  readSecret,
  SECRET_ITEM_DESCRIPTION,
  secretState,
} from "../keychain";
import { nodeLog, supportDir } from "../paths";
import { manualNote, readSettings } from "../settings";
import { makeSplitDnsApi } from "../split-dns-api";
import {
  confirm,
  printNextSteps,
  printSteps,
  runInTerminal,
  runSteps,
  type Step,
  shellQuote,
  sortSteps,
  sudoAll,
} from "../steps";
import { caRootFile, findStorage } from "../storage";
import { TRUST_CREDENTIALS_URL } from "../tailscale";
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
      text: "stop the devsite node, unregister it, and remove devsite.app",
      details: [appPath(ctx), launchAgentPlist(ctx)].filter((p) => existsSync(p)),
      run: () => uninstallNode(ctx),
    });
  }
  const homeDirs = [supportDir(ctx.env), dirname(nodeLog(ctx.env))].filter((d) => existsSync(d));
  if (homeDirs.length > 0) {
    steps.push({
      text: "remove devsite's files in your home folder: its state, settings and log",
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
  const manual = settings.caddy.run === "manual";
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
          details: [`${manualNote("caddy.run")}, so uninstall does not do it`],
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
    const text = "delete devsite.d: devsite's route to the devsite node and its LAN guard snippet";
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
        details: [`${manualNote("caddy.run")}, so uninstall does not reload it`],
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

const DNS_ADMIN_URL = "https://login.tailscale.com/admin/dns";

// One question about a thing the user or other machines also use. The question carries no [Y/n]: the prompt adds it from defaultYes.
type SharedItem = {
  heading: string;
  details: string[];
  question: string;
  defaultYes: boolean;
  done: string;
  kept: string;
  run: () => Promise<void>;
};

// What uninstall asks about after devsite's own files, and what it only says. Read before devsite's own files go: the node answers for the other machines only while it runs, and the settings and the secret go with devsite's files. route: asked once the user says yes to the plan and before its steps run, because devsite.app deletes the route with the secret, and the steps remove both.
type SharedPlan = {
  route: SharedItem | null;
  items: SharedItem[];
  notes: string[];
  showOAuthClientLink: boolean;
};

// sudo prints no command, so the run prints it first.
function asRoot(command: string[], ctx: CliContext) {
  return async () => {
    ctx.stdout.write(`  sudo ${command.map(shellQuote).join(" ")}\n`);
    sudoAll([command], ctx);
  };
}

// The route as uninstall reads and deletes it. A secret devsite.app stored is read by its binary alone, so the binary calls Tailscale's API. A secret stored before #180 trusts `security`, which reads it with no prompt, and an older devsite.app has no route commands, so uninstall calls the API itself.
type RouteAccess = { read: () => Promise<string[] | null>; clear: () => Promise<boolean> };

function routeAccess(ctx: CliContext): RouteAccess | null {
  const state = secretState(ctx);
  if (state === "none") return null;
  if (state === "devsite-app") {
    const route = (command: string) =>
      ctx.runCommand(appNode(ctx), [command], { capture: true, timeoutMs: 15_000 });
    return {
      read: async () => {
        const r = route("read-route");
        return r.status === 0 && !r.error ? r.stdout.split("\n").filter((l) => l !== "") : null;
      },
      clear: async () => route("delete-route").status === 0,
    };
  }
  const secret = readSecret(ctx);
  if (secret === null) return null;
  return makeSplitDnsApi(secret, { DEVSITE_TAILSCALE_API: ctx.env.DEVSITE_TAILSCALE_API }, (s) =>
    ctx.stderr.write(`${s}\n`),
  );
}

async function planRoute(ctx: CliContext, plan: SharedPlan) {
  const api = routeAccess(ctx);
  if (api === null) return;
  plan.showOAuthClientLink = true;
  if ((await readNode()).ok) {
    const other = (await readPeers()).find((p) => p.state === "same-protocol");
    if (other !== undefined) {
      plan.notes.push(`${other.machine}'s node answers, so it takes over the split DNS route.`);
      return;
    }
  }
  const route = await api.read();
  if (route === null) {
    plan.notes.push(
      `devsite could not read the split DNS route from Tailscale's API, so it leaves the route. On your last machine, delete the internal nameserver in the Tailscale admin console: ${DNS_ADMIN_URL}`,
    );
    return;
  }
  if (route.length === 0) return;
  plan.route = {
    heading: "The split DNS route",
    details: [
      `It sends your phone's .internal lookups to ${route.join(", ")}.`,
      "No other machine's node answers, so no machine takes it over.",
    ],
    question: "Delete the internal split DNS route from your tailnet?",
    defaultYes: true,
    done: "The internal split DNS route is deleted.",
    kept: "The internal split DNS route stays.",
    run: async () => {
      if (!(await api.clear())) {
        throw new Error(
          `Tailscale's API did not delete the route. Delete the internal nameserver in the Tailscale admin console: ${DNS_ADMIN_URL}`,
        );
      }
    },
  };
}

async function planTrust(install: CaddyInstall | null, ctx: CliContext, plan: SharedPlan) {
  if (install === null || install.kind === "unknown") return;
  const root = await caRootFile(await findStorage(install, ctx), writeTmp(""));
  if (root === null) return;
  if (exec("security", ["verify-cert", "-c", root, "-p", "ssl"], ctx, true).status !== 0) return;
  plan.items.push({
    heading: "Caddy's local CA",
    details: [
      "This machine trusts it in the System keychain.",
      "Its files in Caddy's storage stay, so a later init reuses the root your other devices trust.",
    ],
    question: "Stop trusting Caddy's local CA on this machine?",
    defaultYes: false,
    done: "This machine no longer trusts Caddy's local CA.",
    kept: "This machine still trusts Caddy's local CA.",
    run: asRoot(["caddy", "untrust", "--cert", root], ctx),
  });
}

// devsite does not record whether it installed these, so each one stays unless the user answers y. caddy.run manual hands every action on the Caddy process to the user, so uninstall asks nothing about its service.
function planBrew(
  install: CaddyInstall | null,
  caddyManual: boolean,
  ctx: CliContext,
  plan: SharedPlan,
) {
  const prefix = brewPrefix(ctx);
  if (prefix === null) return;
  const rootCaddy = install !== null && install.kind !== "unknown" && install.user === "root";
  const caddy = existsSync(join(prefix, "opt", "caddy"));
  if (caddy && !caddyManual && brewService(ctx)?.loaded === true) {
    const stop = ["brew", "services", "stop", "caddy"];
    plan.items.push({
      heading: "Caddy's Homebrew service",
      details: ["It starts Caddy at login. Your own Caddy sites may need it."],
      question: "Stop Caddy's Homebrew service (brew services stop caddy)?",
      defaultYes: false,
      done: "Caddy's Homebrew service is stopped.",
      kept: "Caddy's Homebrew service stays.",
      run: rootCaddy ? asRoot(stop, ctx) : async () => runInTerminal("brew", stop.slice(1), ctx),
    });
  }
  for (const [formula, name] of [
    ["caddy", "Caddy"],
    ["dnsmasq", "dnsmasq"],
  ] as const) {
    if (!existsSync(join(prefix, "opt", formula))) continue;
    plan.items.push({
      heading: `${name} from Homebrew`,
      details: [
        "devsite does not record whether it installed it. Other tools of yours may use it.",
      ],
      question: `Uninstall ${name} (brew uninstall ${formula})?`,
      defaultYes: false,
      done: `${name} is uninstalled.`,
      kept: `${name} stays.`,
      run: async () => runInTerminal("brew", ["uninstall", formula], ctx),
    });
  }
}

async function planShared(ctx: CliContext): Promise<SharedPlan> {
  const plan: SharedPlan = { route: null, items: [], notes: [], showOAuthClientLink: false };
  await planRoute(ctx, plan);
  const read = readSettings(ctx);
  const install = read.ok ? findCaddy(read.settings, ctx) : null;
  await planTrust(install, ctx, plan);
  planBrew(install, read.ok && read.settings.caddy.run === "manual", ctx, plan);
  return plan;
}

// false when the user said yes and the change failed.
async function askItem(item: SharedItem, paint: Paint, ctx: CliContext): Promise<boolean> {
  ctx.stdout.write(`\n${paint(BOLD, item.heading)}\n`);
  for (const d of item.details) ctx.stdout.write(`  ${paint(DIM, d)}\n`);
  if (!(await confirm(paint(BOLD, item.question), ctx, item.defaultYes))) {
    ctx.stdout.write(`${item.kept}\n`);
    return true;
  }
  try {
    await item.run();
    ctx.stdout.write(`${paint(GREEN, item.done)}\n`);
    return true;
  } catch (err) {
    ctx.stderr.write(`${(err as Error).message}\n`);
    return false;
  }
}

// true when every change the user said yes to ran.
async function askShared(plan: SharedPlan, paint: Paint, ctx: CliContext): Promise<boolean> {
  let ok = true;
  for (const note of plan.notes) ctx.stdout.write(`\n${paint(DIM, note)}\n`);
  for (const item of plan.items) ok = (await askItem(item, paint, ctx)) && ok;
  if (plan.showOAuthClientLink) {
    ctx.stdout.write(
      `\n${paint(DIM, `Tailscale does not let devsite's secret delete the Tailscale OAuth client. Once no machine runs devsite, delete the client on the Trust credentials page: ${TRUST_CREDENTIALS_URL}`)}\n`,
    );
  }
  return ok;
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
  // A machine with nothing of devsite's left still gets the questions about what devsite may have installed, so a second run can remove them.
  if (steps.length === 0 && caddy === null) {
    const shared = ctx.stdin.isTTY ? await planShared(ctx) : null;
    if (shared === null || (shared.items.length === 0 && shared.notes.length === 0)) {
      ctx.stdout.write(
        `\n${paint(GREEN, "Nothing to remove: devsite has no files on this machine.")}\n`,
      );
      return 0;
    }
    ctx.stdout.write(`\n${paint(GREEN, "devsite has no files on this machine.")}\n`);
    return (await askShared(shared, paint, ctx)) ? 0 : 1;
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
  const shared = await planShared(ctx);
  let routeOk = true;
  if (steps.length > 0) {
    printSteps("Plan", steps, paint, ctx);
    if (!(await confirm(`\n${paint(BOLD, "Remove devsite from this machine?")}`, ctx))) {
      ctx.stderr.write("Stopped — nothing changed.\n");
      return 1;
    }
    if (shared.route !== null) routeOk = await askItem(shared.route, paint, ctx);
    await runSteps(steps, paint, ctx);
    printNextSteps(steps, paint, ctx);
    ctx.stdout.write(`\n${paint(GREEN, "devsite's own files are removed from this machine.")}\n`);
  }
  if (typeof caddy === "string") {
    ctx.stderr.write(`\n${caddy}\nuninstall leaves your Caddy config as it is.\n`);
  } else if (caddy !== null) {
    printCaddyPlan(caddy, paint, ctx);
    if (await confirm(`\n${paint(BOLD, "Remove devsite's part of your Caddy config?")}`, ctx)) {
      await runSteps(caddy.steps, paint, ctx);
      printNextSteps(caddy.steps, paint, ctx);
      ctx.stdout.write(
        caddy.steps.some((s) => s.handedToUser !== undefined)
          ? "\nDo the next steps above to remove devsite's part of your Caddy config.\n"
          : `\n${paint(GREEN, "devsite's part of your Caddy config is removed.")}\n`,
      );
    } else {
      ctx.stdout.write("Your Caddy config stays as it is.\n");
    }
    if (caddy.firstBackup !== null) {
      ctx.stdout.write(
        `${paint(DIM, `${caddy.firstBackup} holds your Caddyfile from before devsite's first run. uninstall does not restore it, because that would undo your later edits: copy any default_bind line init deleted back from it.`)}\n`,
      );
    }
  }
  const asked = await askShared(shared, paint, ctx);
  return asked && routeOk && typeof caddy !== "string" ? 0 : 1;
}
