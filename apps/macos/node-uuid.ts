// `bun build --compile` keeps bun's own LC_UUID, and the macOS firewall files a program under its UUID: the node would get the allow held for Oven's bun, and no prompt or rule of its own (#177). A random UUID, written before signing, gives the node its own.
import { readFileSync, writeFileSync } from "node:fs";

const MH_MAGIC_64 = 0xfeedfacf;
const LC_UUID = 0x1b;

export function giveOwnUuid(file: Uint8Array): Uint8Array {
  const view = new DataView(file.buffer, file.byteOffset, file.byteLength);
  if (view.getUint32(0, true) !== MH_MAGIC_64) throw new Error("not a thin 64-bit Mach-O");
  const commands = view.getUint32(16, true);
  let at = 32;
  for (let i = 0; i < commands; i++) {
    if (view.getUint32(at, true) === LC_UUID) {
      const uuid = crypto.getRandomValues(new Uint8Array(16));
      uuid[6] = ((uuid[6] ?? 0) & 0x0f) | 0x40;
      uuid[8] = ((uuid[8] ?? 0) & 0x3f) | 0x80;
      file.set(uuid, at + 8);
      return file;
    }
    at += view.getUint32(at + 4, true);
  }
  throw new Error("no LC_UUID in the Mach-O");
}

if (import.meta.main) {
  const path = process.argv[2];
  if (!path) throw new Error("usage: bun apps/macos/node-uuid.ts <compiled node>");
  writeFileSync(path, giveOwnUuid(readFileSync(path)));
}
