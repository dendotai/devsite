// The plan and run of uninstall: the plan's steps, one y for all of them, and every root step in one sudo call. devsite.app's setup has its own in Swift (ADR 0007), and this file goes when uninstall moves there (#227).
import { confirm as yesNo } from "@den-ai/yeah-no";
import type { Repair } from "./checks";
import type { CliContext } from "./context";
import { BOLD, CYAN, DIM, exec, type Paint, type RootCommand, YELLOW } from "./io";

// Enter takes the default, as in apt.
export function confirm(question: string, ctx: CliContext, defaultYes = true): Promise<boolean> {
  return yesNo(question, {
    default: defaultYes,
    input: ctx.stdin,
    output: ctx.stdout as NodeJS.WritableStream,
    brackets: "square",
  });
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

// A root step's commands join the run's one sudo call. A step handed to the user is printed under Next steps instead of running it, because a setting handed that change to the user: a command, or what must be true when devsite cannot know the command.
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
  | {
      handedToUser: string[] | string;
      run?: never;
      root?: never;
      afterRoot?: never;
      manual?: never;
    }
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
}

// The steps handed to the user, after what the run did, so none reads as a step that ran; each one's details (a route it drops) come before its command.
export function printNextSteps(steps: Step[], paint: Paint, ctx: CliContext) {
  const handed = steps.flatMap((s, i) =>
    s.handedToUser === undefined ? [] : [{ s, i, command: s.handedToUser }],
  );
  if (handed.length === 0) return;
  ctx.stdout.write(`\n${paint(BOLD, "Next steps")}\n`);
  for (const { s, i, command } of handed) {
    const line = typeof command === "string" ? command : command.map(shellQuote).join(" ");
    ctx.stdout.write(`  ${stepLine(s, i, steps.length, paint)}\n`);
    for (const d of s.details ?? []) ctx.stdout.write(`     ${paint(DIM, d)}\n`);
    ctx.stdout.write(`     ${line}\n`);
  }
}
