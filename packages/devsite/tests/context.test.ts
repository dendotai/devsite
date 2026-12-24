// How the CLI runs a program, on real programs.
import { spawnSync } from "node:child_process";
import { expect, test } from "vitest";
import { processContext } from "../src/context";

const { runCommand, env } = processContext();

test("a captured run gives the program's output and exit code", () => {
  const r = runCommand("sh", ["-c", "echo out; exit 3"], { capture: true });
  expect(r).toEqual({ status: 3, stdout: "out\n", error: undefined });
});

test("a captured run keeps the program's errors off the terminal", () => {
  const context = JSON.stringify(new URL("../src/context.ts", import.meta.url));
  const script = `const { processContext } = await import(${context});
processContext().runCommand("sh", ["-c", "echo err >&2"], { capture: true });`;
  const r = spawnSync(process.execPath, ["--input-type=module", "-e", script], {
    encoding: "utf8",
  });
  expect(r).toMatchObject({ status: 0, stderr: "" });
});

test("a run that shares the terminal gives only the exit code", () => {
  expect(runCommand("sh", ["-c", "exit 3"], { capture: false })).toEqual({
    status: 3,
    stdout: "",
    error: undefined,
  });
});

test("a program that is not on PATH is a failed run with its error", () => {
  const r = runCommand("devsite-no-such-program", [], { capture: true });
  expect(r).toMatchObject({ status: 1, stdout: "", error: { code: "ENOENT" } });
});

test("a program that a signal ends is a failed run", () => {
  expect(runCommand("sh", ["-c", "kill -KILL $$"], { capture: true }).status).toBe(1);
});

test("the CLI reads the environment of its process", () => {
  expect(env.DEVSITE_RELEASE_URL).toBe(process.env.DEVSITE_RELEASE_URL);
});
