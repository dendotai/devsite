// The plan and run that init and uninstall share: the plan's steps, one y for all of them, and every root step in one sudo call.
import type { Repair } from "./checks";
import type { CliContext } from "./context";
import { BOLD, CYAN, DIM, exec, type Paint, type RootCommand, YELLOW } from "./io";

export const CTRL_C = "\x03";

// One key answers, with no Enter: raw mode hands over each key press as it comes. Ctrl-C arrives as a plain byte in raw mode.
async function readKey(question: string, ctx: CliContext): Promise<string> {
  ctx.stdout.write(question);
  const stdin = ctx.stdin as CliContext["stdin"] & { setRawMode?: (on: boolean) => unknown };
  stdin.setRawMode?.(true);
  stdin.resume();
  // Paused inside the listener: a key typed ahead stays buffered for the next prompt instead of flowing out unheard.
  const key = await new Promise<string>((resolve) => {
    stdin.once("data", (d) => {
      stdin.pause();
      resolve(String(d));
    });
  });
  stdin.setRawMode?.(false);
  return key;
}

const LAYOUT_HINT =
  "Press y or n. A non-Latin layout types another letter, so switch to a Latin layout.";

// y or n, read through the layout map, so the Y key answers on any layout. Any other key asks again.
async function readAnswer(
  question: string,
  ctx: CliContext,
): Promise<"y" | "n" | "enter" | "stop"> {
  // The lookup runs while the question waits for a key: its cold start is about a second.
  const letters = ctx.latinLetters();
  for (;;) {
    const key = await readKey(question, ctx);
    if (key.startsWith(CTRL_C)) return "stop";
    if (/^[\r\n]/.test(key)) return "enter";
    const typed = ([...key][0] ?? "").toLowerCase();
    const letter = (await letters).get(typed) ?? typed;
    if (letter === "y" || letter === "n") return letter;
    ctx.stdout.write(`\n${LAYOUT_HINT}\n`);
  }
}

// Ctrl-C reads as "stop". Enter takes the default, as in apt: yes unless defaultYes is false, for a question shown as [y/N].
export async function confirm(
  question: string,
  ctx: CliContext,
  defaultYes = true,
): Promise<boolean> {
  const answer = await readAnswer(question, ctx);
  const yes = answer === "y" || (answer === "enter" && defaultYes);
  ctx.stdout.write(`${yes ? "y" : "n"}\n`);
  return yes;
}

// Runs the command where the user sees it, sharing the terminal (a sudo password prompt needs it); a failure stops init.
export function runInTerminal(cmd: string, args: string[], ctx: CliContext) {
  if (exec(cmd, args, ctx).status !== 0) throw new Error(`\`${[cmd, ...args].join(" ")}\` failed`);
}

const SHELL_SAFE = /^[\w@%+=:,./-]+$/;
export function shellQuote(arg: string): string {
  return SHELL_SAFE.test(arg) ? arg : `'${arg.replaceAll("'", `'\\''`)}'`;
}

// Every root step in one sudo call, so sudo asks for the password at most once per run. sudo prints its prompt only when it asks; the blank line sets it apart from the steps above.
export function sudoAll(commands: string[][], ctx: CliContext) {
  const script = commands.map((c) => c.map(shellQuote).join(" ")).join(" && ");
  runInTerminal("sudo", ["-p", "\n  Password for sudo (%u): ", "sh", "-c", script], ctx);
}

// A root step's commands join the run's one sudo call. A step handed to the user is a command printed after the run instead of running it, because a setting handed that change to the user.
// afterRoot: runs after the sudo call, so a root step can still use what it deletes.
// A manual step is one only the user can do, in a web page; the run guides it after the root steps.
// repair: the red check this step fixes, so a check still red after the run names the step.
// planNote: printed after the text in the plan only, where it points at what the plan prints below it.
export type Step = { text: string; planNote?: string; details?: string[]; repair?: Repair } & (
  | {
      run: () => Promise<void>;
      root?: never;
      afterRoot?: never;
      handedToUser?: never;
      manual?: never;
    }
  | { root: RootCommand[]; run?: never; afterRoot?: never; handedToUser?: never; manual?: never }
  | {
      afterRoot: () => Promise<void>;
      run?: never;
      root?: never;
      handedToUser?: never;
      manual?: never;
    }
  | { handedToUser: string[]; run?: never; root?: never; afterRoot?: never; manual?: never }
  | {
      manual: () => Promise<void>;
      run?: never;
      root?: never;
      afterRoot?: never;
      handedToUser?: never;
    }
);

// The order the steps run in, so the plan numbers them the same way.
export function sortSteps(steps: Step[]): Step[] {
  const rank = (s: Step) => (s.run ? 0 : s.root ? 1 : s.afterRoot ? 2 : s.manual ? 3 : 4);
  return steps.sort((a, b) => rank(a) - rank(b));
}

export function stepLine(
  step: Step,
  i: number,
  total: number,
  paint: Paint,
  inPlan = false,
): string {
  const tag = step.root
    ? `  ${paint(YELLOW, "[sudo]")}`
    : step.manual
      ? `  ${paint(CYAN, "[manual]")}`
      : "";
  const note = inPlan ? (step.planNote ?? "") : "";
  return `${paint(BOLD, `Step ${i + 1} of ${total}:`)} ${step.text}${note}${tag}`;
}

export function printSteps(heading: string, steps: Step[], paint: Paint, ctx: CliContext) {
  ctx.stdout.write(`\n${paint(BOLD, heading)}\n`);
  steps.forEach((s, i) => {
    ctx.stdout.write(`  ${stepLine(s, i, steps.length, paint, true)}\n`);
    for (const d of s.details ?? []) ctx.stdout.write(`     ${paint(DIM, d)}\n`);
  });
}

// onRootDone runs between the sudo call and the afterRoot steps.
export async function runSteps(
  steps: Step[],
  paint: Paint,
  ctx: CliContext,
  onRootDone: () => Promise<void> = async () => {},
) {
  for (const [i, s] of steps.entries()) {
    if (s.run === undefined) continue;
    ctx.stdout.write(`\n${stepLine(s, i, steps.length, paint)}\n`);
    await s.run();
  }
  const root = steps.flatMap((s, i) => (s.root ? [{ s, i, root: s.root }] : []));
  if (root.length > 0) {
    ctx.stdout.write("\n");
    for (const r of root) {
      ctx.stdout.write(`${stepLine(r.s, r.i, steps.length, paint)}\n`);
      for (const c of r.root) {
        ctx.stdout.write(`  ${c.shown ?? `sudo ${c.map(shellQuote).join(" ")}`}\n`);
      }
    }
    sudoAll(
      root.flatMap((r) => r.root),
      ctx,
    );
  }
  await onRootDone();
  for (const [i, s] of steps.entries()) {
    if (s.afterRoot === undefined) continue;
    ctx.stdout.write(`\n${stepLine(s, i, steps.length, paint)}\n`);
    await s.afterRoot();
  }
  for (const [i, s] of steps.entries()) {
    if (s.manual === undefined) continue;
    ctx.stdout.write(`\n${stepLine(s, i, steps.length, paint)}\n`);
    for (const d of s.details ?? []) ctx.stdout.write(`  ${d}\n`);
    await s.manual();
  }
  for (const [i, s] of steps.entries()) {
    if (s.handedToUser === undefined) continue;
    ctx.stdout.write(
      `\n${stepLine(s, i, steps.length, paint)}\n  ${s.handedToUser.map(shellQuote).join(" ")}\n`,
    );
  }
}
