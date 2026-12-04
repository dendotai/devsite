// Where devsite keeps its files on this machine (ADR 0005): settings and state in Application Support, logs in ~/Library/Logs.
import { homedir } from "node:os";
import { join } from "node:path";

// DEVSITE_USER_HOME points every path at a scratch home in tests, and DEVSITE_SYSTEM_ROOT the paths outside the home (root-owned files, /Applications) at a scratch dir.
export type PathsEnv = { DEVSITE_USER_HOME?: string; DEVSITE_SYSTEM_ROOT?: string };

export const userHome = (env: PathsEnv) => env.DEVSITE_USER_HOME || homedir();

export const systemPath = (env: PathsEnv, ...parts: string[]) =>
  join(env.DEVSITE_SYSTEM_ROOT || "/", ...parts);

export const supportDir = (env: PathsEnv) =>
  join(userHome(env), "Library", "Application Support", "devsite");
export const settingsFile = (env: PathsEnv) => join(supportDir(env), "config.json");
export const stateFile = (env: PathsEnv) => join(supportDir(env), "state.json");
export const nodeLog = (env: PathsEnv) =>
  join(userHome(env), "Library", "Logs", "devsite", "node.log");
