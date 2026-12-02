// The start command (#96): the line that last started a project's dev server, in the folder it ran in, for the offline page. The node finds it from the dev server's pid, so a client that is not the Vite plugin gets it too (ADR 0005).
import { execFile } from "node:child_process";
import { basename, dirname } from "node:path";

export type StartCommand = { cwd: string; command: string };

const NPM_ENV_KEYS = [
  "INIT_CWD",
  "npm_package_json",
  "npm_package_name",
  "npm_lifecycle_event",
] as const;

// The npm values the dev server's process sends; only it can read them.
export type NpmEnv = Partial<Record<(typeof NPM_ENV_KEYS)[number], string>>;

export function npmEnvOf(sent: unknown): NpmEnv {
  const env: NpmEnv = {};
  if (typeof sent !== "object" || sent === null) return env;
  for (const key of NPM_ENV_KEYS) {
    const value = (sent as NpmEnv)[key];
    if (typeof value === "string") env[key] = value;
  }
  return env;
}

// program: the executable, from ps's comm column, as a path can hold a space; rest: the arguments after it, with a leading space.
type Proc = {
  pid: number;
  ppid: number;
  tpgid: number;
  tty: string | null;
  program: string;
  rest: string;
};

const PS_ARGS = ["-ww", "-A", "-o", "pid=,ppid=,tpgid=,tty=,args="];
const COMM_ARGS = ["-ww", "-A", "-o", "pid=,comm="];
const RUN_MS = 2000;

function parseComms(text: string): Map<number, string> {
  const comms = new Map<number, string>();
  for (const line of text.split("\n")) {
    const m = line.match(/^\s*(\d+)\s+(.*)$/);
    if (m?.[1] !== undefined && m[2] !== undefined) comms.set(Number(m[1]), m[2]);
  }
  return comms;
}

function parsePs(psText: string, commText: string): Map<number, Proc> {
  const comms = parseComms(commText);
  const procs = new Map<number, Proc>();
  for (const line of psText.split("\n")) {
    const m = line.match(/^\s*(\d+)\s+(\d+)\s+(-?\d+)\s+(\S+)\s+(.*)$/);
    if (m === null) continue;
    const [, pid = "", ppid = "", tpgid = "", tty = "", args = ""] = m;
    // npm rewrites its title, and Linux's comm is a short name: then the program is the first word.
    const comm = comms.get(Number(pid));
    const program =
      comm !== undefined && (args === comm || args.startsWith(`${comm} `))
        ? comm
        : (args.split(" ")[0] ?? "");
    procs.set(Number(pid), {
      pid: Number(pid),
      ppid: Number(ppid),
      tpgid: Number(tpgid),
      // `??` on macOS and `?` on Linux: a process with no terminal.
      tty: /^\?+$/.test(tty) ? null : tty,
      program,
      rest: args.slice(program.length),
    });
  }
  return procs;
}

const SHELLS = /^-?(?:sh|bash|zsh|dash|ksh|fish|tcsh|csh)$/;

const isShell = (p: Proc) => SHELLS.test(basename(p.program));
// An interactive shell takes no `-c` (`zsh -c …`, `bash -lc …`).
const isInteractiveShell = (p: Proc) => isShell(p) && !/ -[a-zA-Z]*c(?: |$)/.test(p.rest);

const MANAGERS = /^(?:bunx?|npm|npx|pnpm|yarn)$/;
// pnpm and yarn run as a node script: `node <path>/pnpm.cjs`, `node <path>/yarn-3.6.4.cjs`.
const MANAGER_SCRIPT = /^(pnpm|yarn|npm)(?:-cli|-[\d.]+)?(?:\.c?js)?$/;

// The command as typed, with a package manager named by its own name; null for any other program.
function managerCommand(p: Proc): string | null {
  const name = basename(p.program);
  if (MANAGERS.test(name)) return `${name}${p.rest}`;
  if (name !== "node") return null;
  const m = p.rest.match(/^ (\S+)(.*)$/);
  const script = m?.[1] === undefined ? null : basename(m[1]).match(MANAGER_SCRIPT);
  return script?.[1] === undefined ? null : `${script[1]}${m?.[2] ?? ""}`;
}

// ps drops quotes, so each of these was typed inside quotes, and the line would run another command.
const QUOTED_ONLY = /[&|;<>$'"`]/;

function ancestors(procs: Map<number, Proc>, pid: number): Proc[] {
  const chain: Proc[] = [];
  const seen = new Set<number>();
  for (let p = procs.get(pid); p !== undefined && !seen.has(p.pid); p = procs.get(p.ppid)) {
    seen.add(p.pid);
    chain.push(p);
  }
  return chain;
}

// At a terminal: the foreground job of the outermost terminal, as muxa and mprocs give each command a pty of its own; a job in the background leaves the shell in the foreground, so then the shell's child. With no terminal (an agent's shell, an IDE task): the topmost package-manager command below the first program that is neither one nor a shell.
function typedIndex(chain: Proc[]): number {
  const dev = chain[0];
  if (dev === undefined) return -1;
  if (dev.tty !== null) {
    const outer = chain.filter((p) => p.tty !== null).at(-1) as Proc;
    const job = chain.findIndex((p) => p.pid === outer.tpgid);
    if (job !== -1 && !isInteractiveShell(chain[job] as Proc)) return job;
    return chain.findIndex((_, i) => {
      const parent = chain[i + 1];
      return parent !== undefined && isInteractiveShell(parent);
    });
  }
  let top = -1;
  for (const [i, p] of chain.entries()) {
    const manager = managerCommand(p) !== null;
    if (i > 0 && !manager && !isShell(p)) break;
    if (manager) top = i;
  }
  return top;
}

// pid: the process whose folder is the cwd, unless cwd is given.
export type Picked = { pid: number; command: string; cwd?: string };

export function pickStartCommand(
  psText: string,
  commText: string,
  pid: number,
  env: NpmEnv,
): Picked | null {
  const chain = ancestors(parsePs(psText, commText), pid);
  const i = typedIndex(chain);
  const typed = chain[i];
  if (typed === undefined) return null;
  const command = managerCommand(typed) ?? `${typed.program}${typed.rest}`;
  if (QUOTED_ONLY.test(command)) return null;
  const npms = chain.slice(0, i + 1).filter((p) => managerCommand(p)?.startsWith("npm "));
  const { INIT_CWD, npm_package_json, npm_package_name, npm_lifecycle_event } = env;
  if (
    command.startsWith("npm ") &&
    npms.length === 1 &&
    INIT_CWD !== undefined &&
    npm_package_json !== undefined &&
    npm_package_name !== undefined &&
    npm_lifecycle_event !== undefined &&
    dirname(npm_package_json) !== INIT_CWD
  ) {
    const rebuilt = `npm run ${npm_lifecycle_event} -w ${npm_package_name}`;
    return QUOTED_ONLY.test(rebuilt) ? null : { pid: typed.pid, command: rebuilt, cwd: INIT_CWD };
  }
  return { pid: typed.pid, command };
}

function run(cmd: string, args: string[]): Promise<string | null> {
  return new Promise((resolve) => {
    execFile(cmd, args, { timeout: RUN_MS, maxBuffer: 16 * 1024 * 1024 }, (err, stdout) =>
      resolve(err ? null : stdout),
    );
  });
}

async function cwdOf(pid: number): Promise<string | null> {
  const out = await run("lsof", ["-a", "-p", String(pid), "-d", "cwd", "-Fn"]);
  const line = out?.split("\n").find((l) => l.startsWith("n"));
  return line === undefined ? null : line.slice(1);
}

export async function findStartCommand(pid: number, env: NpmEnv): Promise<StartCommand | null> {
  const [ps, comms] = await Promise.all([run("ps", PS_ARGS), run("ps", COMM_ARGS)]);
  if (ps === null || comms === null) return null;
  const picked = pickStartCommand(ps, comms, pid, env);
  if (picked === null) return null;
  const cwd = picked.cwd ?? (await cwdOf(picked.pid));
  return cwd === null ? null : { cwd, command: picked.command };
}

const SAFE_PATH = /^[\w@%+=:,./~-]*$/;
const quote = (s: string) => `'${s.replaceAll("'", "'\\''")}'`;

// shown: the folder as the page names it (`~` for the home).
export function startLineOf(sc: StartCommand, shown: (folder: string) => string): string {
  const folder = shown(sc.cwd);
  const path = SAFE_PATH.test(folder)
    ? folder
    : folder.startsWith("~/")
      ? `~/${quote(folder.slice(2))}`
      : quote(folder);
  return `cd ${path} && ${sc.command}`;
}
