// The Tailscale OAuth client secret (`dns` scope) that lets the node write the split DNS route (#110). The working copy is a generic password in the login Keychain, where the node reads it with no one present; the user keeps a copy in their secret store.
// devsite.app's node binary stores it (#180), so the item trusts the node alone and any other program, `security` included, gets a prompt for it.
import { execFile } from "node:child_process";
import type { CliContext } from "./context";
import { exec } from "./io";
import { appNode } from "./node/install";

const KEYCHAIN_SERVICE = "devsite";
const KEYCHAIN_ACCOUNT = "tailscale-oauth-client-secret";
export const SECRET_ITEM_DESCRIPTION = `login Keychain, service ${KEYCHAIN_SERVICE}, account ${KEYCHAIN_ACCOUNT}`;
// The comment the node gives the item it stores (apps/macos/Sources/DevsiteNode/Keychain.swift); an item with no such comment was stored before #180, through `security`, which it trusts.
export const SECRET_COMMENT = "Only devsite.app reads this secret with no prompt.";

// Tailscale prints an OAuth client secret as `tskey-client-<client ID>-<secret>`.
export const SECRET_RE = /^tskey-client-[A-Za-z0-9]+-[A-Za-z0-9]+$/;

const SECURITY = "security";

// none: the Keychain holds no secret. any-program: it holds one stored before #180, which any program reads with no prompt. devsite-app: it holds one only devsite.app reads with no prompt.
export type SecretState = "none" | "any-program" | "devsite-app";

// `security` with no -w prints the item's attributes and never the password, so this check keeps the secret out of the output and shows no prompt.
export function secretState(ctx: CliContext): SecretState {
  const args = ["find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT];
  const r = exec(SECURITY, args, ctx, true);
  if (r.status !== 0) return "none";
  return r.out.includes(`"icmt"<blob>="${SECRET_COMMENT}"`) ? "devsite-app" : "any-program";
}

export const hasSecret = (ctx: CliContext) => secretState(ctx) !== "none";

// The node binary reads the secret from stdin, so it never shows in the process list as an argument would. The binary cannot replace an item that `security` stored, and `security` deletes either kind with no prompt, so the old item goes first. When the binary fails, `security` stores the secret the old way, so the user keeps it.
export function storeSecret(secret: string, ctx: CliContext): boolean {
  deleteSecret(ctx);
  const r = ctx.runCommand(appNode(ctx), ["store-secret"], { capture: true, input: `${secret}\n` });
  if (r.status === 0 && !r.error && secretState(ctx) === "devsite-app") return true;
  deleteSecret(ctx);
  storeWithSecurity(secret, ctx);
  return false;
}

// `security -i` reads its command from stdin, so the secret stays out of the process list.
function storeWithSecurity(secret: string, ctx: CliContext) {
  const line = [
    "add-generic-password",
    "-s",
    KEYCHAIN_SERVICE,
    "-a",
    KEYCHAIN_ACCOUNT,
    "-w",
    secret,
  ];
  ctx.runCommand(SECURITY, ["-i"], { capture: true, input: `${line.join(" ")}\n` });
}

// Moves a secret stored before #180 to an item only devsite.app reads. `security` reads the old item with no prompt, because the item trusts it.
export function limitSecret(ctx: CliContext): boolean {
  const secret = readSecretForCli(ctx);
  return secret !== null && storeSecret(secret, ctx);
}

const READ_ARGS = ["find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT, "-w"];

// The TypeScript node's read, which runs off macOS in tests only; devsite.app's node reads the Keychain itself. DEVSITE_SECURITY names a stand-in for `security`. null when the Keychain holds no secret or is locked.
export function readSecret(env: { DEVSITE_SECURITY?: string }): Promise<string | null> {
  return new Promise((resolve) => {
    execFile(env.DEVSITE_SECURITY || SECURITY, READ_ARGS, { timeout: 3000 }, (err, stdout) => {
      const secret = stdout.trim();
      resolve(err || secret === "" ? null : secret);
    });
  });
}

// The CLI's read, through its runner. null when the Keychain holds no secret or is locked.
export function readSecretForCli(ctx: CliContext): string | null {
  const r = exec(SECURITY, READ_ARGS, ctx, true);
  return r.status === 0 && r.out !== "" ? r.out : null;
}

// true when the Keychain held the secret and `security` deleted it.
export function deleteSecret(ctx: CliContext): boolean {
  const args = ["delete-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT];
  return exec(SECURITY, args, ctx, true).status === 0;
}
