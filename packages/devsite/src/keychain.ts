// The Tailscale OAuth client secret (`dns` scope) that lets the node write the split DNS route (#110), as `uninstall` reads and deletes it. The working copy is a generic password in the login Keychain, where the node reads it with no one present; the user keeps a copy in their secret store.
// devsite.app stores it (#180, apps/macos/Sources/DevsiteSetup/SecretSteps.swift), so the item trusts devsite.app alone and any other program, `security` included, gets a prompt for it.
import type { CliContext } from "./context";
import { exec } from "./io";

const KEYCHAIN_SERVICE = "devsite";
const KEYCHAIN_ACCOUNT = "tailscale-oauth-client-secret";
export const SECRET_ITEM_DESCRIPTION = `login Keychain, service ${KEYCHAIN_SERVICE}, account ${KEYCHAIN_ACCOUNT}`;
// The comment devsite.app gives the item it stores (apps/macos/Sources/DevsiteNode/Keychain.swift); an item with no such comment was stored before #180, through `security`, which it trusts.
export const SECRET_COMMENT = "Only devsite.app reads this secret with no prompt.";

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

const READ_ARGS = ["find-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT, "-w"];

// null when the Keychain holds no secret or is locked.
export function readSecret(ctx: CliContext): string | null {
  const r = exec(SECURITY, READ_ARGS, ctx, true);
  return r.status === 0 && r.out !== "" ? r.out : null;
}

// true when the Keychain held the secret and `security` deleted it.
export function deleteSecret(ctx: CliContext): boolean {
  const args = ["delete-generic-password", "-s", KEYCHAIN_SERVICE, "-a", KEYCHAIN_ACCOUNT];
  return exec(SECURITY, args, ctx, true).status === 0;
}
