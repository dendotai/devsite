// The start command (#96): the line that started a dev server, found from a made-up process table in the shape `ps -ww -A -o pid=,ppid=,tpgid=,tty=,args=` prints on macOS.
import { expect, test } from "bun:test";
import { pickStartCommand, startLineOf } from "../src/node/start-command";

const ROOT = "/Users/me/Projects/shop";
const APP = `${ROOT}/apps/web`;
const BUN = "/Users/me/.bun/bin/bun";
const VITE = `${APP}/node_modules/.bin/vite`;

// [pid, ppid, tpgid, tty, args, comm]; comm, the executable, is the first word of args unless given. The last row is the dev server.
type Row = [number, number, number, string, string, string?];

const ps = (rows: Row[]) =>
  rows.map(([pid, ppid, tpgid, tty, args]) => `${pid} ${ppid} ${tpgid} ${tty} ${args}`).join("\n");

const comms = (rows: Row[]) =>
  rows.map(([pid, , , , args, comm]) => `${pid} ${comm ?? args.split(" ")[0]}`).join("\n");

const devPid = (rows: Row[]) => (rows.at(-1) as Row)[0];

// A Terminal window: login and the interactive shell, on ttys003; the job typed there is pid 20.
const terminal = (tpgid = 20): Row[] => [
  [1, 0, 0, "??", "/sbin/launchd"],
  [9, 1, 0, "??", "/System/Applications/Utilities/Terminal.app/Contents/MacOS/Terminal"],
  [10, 9, tpgid, "ttys003", "login -pf me"],
  [11, 10, tpgid, "ttys003", "-zsh"],
];

const onTty = (rows: [number, number, string, string?][], tpgid = 20): Row[] => [
  ...terminal(tpgid),
  ...rows.map(([pid, ppid, args, comm]): Row => [pid, ppid, tpgid, "ttys003", args, comm]),
];

function pick(rows: Row[], env = {}) {
  return pickStartCommand(ps(rows), comms(rows), devPid(rows), env);
}

test("bun dev typed in the app folder", () => {
  const rows = onTty([
    [20, 11, `${BUN} dev`],
    [21, 20, `${BUN} ${VITE}`],
  ]);
  expect(pick(rows)).toEqual({ pid: 20, command: "bun dev" });
});

test("bun dev typed at the root, whose script filters to the app", () => {
  const rows = onTty([
    [20, 11, `${BUN} dev`],
    [21, 20, `${BUN} run --filter web dev`],
    [22, 21, `${BUN} ${VITE}`],
  ]);
  expect(pick(rows)).toEqual({ pid: 20, command: "bun dev" });
});

test("bun run --filter web dev typed at the root", () => {
  const rows = onTty([
    [20, 11, `${BUN} run --filter web dev`],
    [21, 20, `${BUN} ${VITE}`],
  ]);
  expect(pick(rows)).toEqual({ pid: 20, command: "bun run --filter web dev" });
});

test("npm run dev typed in the app folder: npm's title replaces its argv, and comm names node", () => {
  const rows = onTty([
    [20, 11, "npm run dev", "/opt/homebrew/bin/node"],
    [21, 20, "sh -c vite"],
    [22, 21, `node ${VITE}`],
  ]);
  const env = { INIT_CWD: APP, npm_package_json: `${APP}/package.json` };
  expect(pick(rows, env)).toEqual({ pid: 20, command: "npm run dev" });
});

test("npm run dev -w web typed at the root: npm's title drops -w, so the command is rebuilt in INIT_CWD", () => {
  const rows = onTty([
    [20, 11, "npm run dev"],
    [21, 20, "sh -c vite"],
    [22, 21, `node ${VITE}`],
  ]);
  const env = {
    INIT_CWD: ROOT,
    npm_package_json: `${APP}/package.json`,
    npm_package_name: "web",
    npm_lifecycle_event: "dev",
  };
  expect(pick(rows, env)).toEqual({ pid: 20, command: "npm run dev -w web", cwd: ROOT });
});

test("a root npm script that delegates with -w: the top npm's title is what was typed", () => {
  const rows = onTty([
    [20, 11, "npm run dev"],
    [21, 20, "sh -c npm run dev -w web"],
    [22, 21, "npm run dev"],
    [23, 22, "sh -c vite"],
    [24, 23, `node ${VITE}`],
  ]);
  const env = {
    INIT_CWD: ROOT,
    npm_package_json: `${APP}/package.json`,
    npm_package_name: "web",
    npm_lifecycle_event: "dev",
  };
  expect(pick(rows, env)).toEqual({ pid: 20, command: "npm run dev" });
});

test.each([
  ["pnpm dev", "node /opt/homebrew/bin/pnpm dev"],
  ["pnpm --filter web dev", "node /Users/me/Library/pnpm/pnpm.cjs --filter web dev"],
  ["pnpm -C apps/web dev", "node /opt/homebrew/bin/pnpm -C apps/web dev"],
  ["yarn dev", "node /opt/homebrew/bin/yarn dev"],
  ["yarn workspace web dev", "node /Users/me/.yarn/releases/yarn-3.6.4.cjs workspace web dev"],
])("%s: the node script of the package manager is named as typed", (command, args) => {
  const rows = onTty([
    [20, 11, args],
    [21, 20, `node ${VITE}`],
  ]);
  expect(pick(rows)).toEqual({ pid: 20, command });
});

test("node and bun running a file typed at the root: the dev server is the typed command", () => {
  expect(pick(onTty([[20, 11, "node apps/web/probe.mjs"]]))).toEqual({
    pid: 20,
    command: "node apps/web/probe.mjs",
  });
  expect(pick(onTty([[20, 11, `${BUN} apps/web/probe.mjs`]]))).toEqual({
    pid: 20,
    command: "bun apps/web/probe.mjs",
  });
});

test("a bun whose path holds a space is still named bun", () => {
  const rows = onTty([
    [
      20,
      11,
      "/Users/me/Library/Application Support/bun/bun dev",
      "/Users/me/Library/Application Support/bun/bun",
    ],
    [21, 20, `node ${VITE}`],
  ]);
  expect(pick(rows)).toEqual({ pid: 20, command: "bun dev" });
});

test("an argument that ends in a package manager's name does not make the program one", () => {
  const rows = onTty([
    [20, 11, "node scripts/dev.mjs --cache ./tmp/bun", "/opt/homebrew/bin/node"],
  ]);
  expect(pick(rows)).toEqual({ pid: 20, command: "node scripts/dev.mjs --cache ./tmp/bun" });
  const agentRows: Row[] = [
    ...agent,
    [7, 6, 0, "??", "node scripts/dev.mjs --cache ./tmp/bun", "/opt/homebrew/bin/node"],
  ];
  expect(pick(agentRows)).toBeNull();
});

test("a typed line that held quotes: ps drops them, so there is no command", () => {
  const rows = onTty([
    [20, 11, "muxa cd apps/web && bun dev"],
    [21, 20, `${BUN} dev`],
    [22, 21, `node ${VITE}`],
  ]);
  expect(pick(rows)).toBeNull();
});

test("muxa started by a root bun dev: its commands run on their own ptys, and the outer terminal's job is the command", () => {
  const rows: Row[] = [
    ...onTty([
      [20, 11, `${BUN} dev`],
      [21, 20, "muxa"],
    ]),
    [30, 21, 30, "ttys010", "sh -c cd apps/web && bun dev"],
    [31, 30, 30, "ttys010", `${BUN} dev`],
    [32, 31, 30, "ttys010", `node ${VITE}`],
  ];
  expect(pick(rows)).toEqual({ pid: 20, command: "bun dev" });
});

test("a job sent to the background: the shell holds the terminal, so the command is the shell's child", () => {
  const rows = onTty(
    [
      [20, 11, `${BUN} dev`],
      [21, 20, `node ${VITE}`],
    ],
    11,
  );
  expect(pick(rows)).toEqual({ pid: 20, command: "bun dev" });
});

// An agent's shell, as Claude Code runs `cd apps/web && bun dev`: no terminal.
const agent: Row[] = [
  [1, 0, 0, "??", "/sbin/launchd"],
  [5, 1, 0, "??", "/Users/me/.local/bin/claude"],
  [6, 5, 0, "??", "/bin/zsh -c cd apps/web && bun dev"],
];

test("no terminal: the topmost package-manager command below the first other program", () => {
  const rows: Row[] = [...agent, [7, 6, 0, "??", `${BUN} dev`], [8, 7, 0, "??", `node ${VITE}`]];
  expect(pick(rows)).toEqual({ pid: 7, command: "bun dev" });
});

test("no terminal and no package manager: there is no command", () => {
  expect(pick([...agent, [7, 6, 0, "??", "node probe.mjs"]])).toBeNull();
});

test("a pid the process table does not hold: there is no command", () => {
  expect(pickStartCommand(ps(terminal()), comms(terminal()), 999, {})).toBeNull();
});

test("the line names the folder from the home as ~, and quotes a folder that holds a space", () => {
  const shown = (f: string) => f.replace(/^\/Users\/me/, "~");
  expect(startLineOf({ cwd: ROOT, command: "bun dev" }, shown)).toBe(
    "cd ~/Projects/shop && bun dev",
  );
  expect(startLineOf({ cwd: "/Users/me/My Projects/shop", command: "bun dev" }, shown)).toBe(
    "cd ~/'My Projects/shop' && bun dev",
  );
  expect(startLineOf({ cwd: "/Volumes/it's here", command: "bun dev" }, shown)).toBe(
    "cd '/Volumes/it'\\''s here' && bun dev",
  );
});
