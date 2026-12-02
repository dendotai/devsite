import { expect, test } from "bun:test";
import { giveOwnUuid } from "../apps/macos/node-uuid";

const LC_SEGMENT_64 = 0x19;
const LC_UUID = 0x1b;
const BUN_UUID = Uint8Array.from({ length: 16 }, (_, i) => i + 1);

// A thin 64-bit Mach-O header, then a segment command and a UUID command.
function machO(): Uint8Array {
  const buf = new Uint8Array(32 + 72 + 24);
  const v = new DataView(buf.buffer);
  v.setUint32(0, 0xfeedfacf, true);
  v.setUint32(16, 2, true); // ncmds
  v.setUint32(20, 72 + 24, true); // sizeofcmds
  v.setUint32(32, LC_SEGMENT_64, true);
  v.setUint32(36, 72, true);
  buf.fill(0xaa, 40, 104);
  v.setUint32(104, LC_UUID, true);
  v.setUint32(108, 24, true);
  buf.set(BUN_UUID, 112);
  return buf;
}

test("the node gets a random version-4 UUID and keeps every other byte", () => {
  const before = machO();
  const after = giveOwnUuid(before.slice());
  const uuid = after.subarray(112, 128);
  expect(uuid).not.toEqual(BUN_UUID);
  expect((uuid[6] ?? 0) >> 4).toBe(4);
  expect((uuid[8] ?? 0) >> 6).toBe(0b10);
  expect(after.subarray(0, 112)).toEqual(before.subarray(0, 112));
});

test("two builds get two UUIDs", () => {
  const a = giveOwnUuid(machO()).subarray(112, 128);
  const b = giveOwnUuid(machO()).subarray(112, 128);
  expect(a).not.toEqual(b);
});

test("a file that is not a thin 64-bit Mach-O is refused", () => {
  const fat = machO();
  new DataView(fat.buffer).setUint32(0, 0xbebafeca, true);
  expect(() => giveOwnUuid(fat)).toThrow("not a thin 64-bit Mach-O");
});

test("a Mach-O with no UUID command is refused", () => {
  const none = machO();
  new DataView(none.buffer).setUint32(104, 0x2, true);
  expect(() => giveOwnUuid(none)).toThrow("no LC_UUID");
});
