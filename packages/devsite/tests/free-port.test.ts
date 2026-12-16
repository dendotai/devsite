import { expect, spyOn, test } from "bun:test";
import { freePort } from "./free-port";

// #191: tests failed when two picks were one port.
test("freePort never gives a port that it gave just before", async () => {
  const draws = [0.5, 0.5, 0.2];
  const random = spyOn(Math, "random").mockImplementation(() => draws.shift() ?? 0.8);
  try {
    const first = await freePort();
    expect(await freePort()).not.toBe(first);
  } finally {
    random.mockRestore();
  }
});
