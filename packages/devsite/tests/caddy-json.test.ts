// The JSON file uninstall edits keeps the user's own format.
import { expect, test } from "bun:test";
import { formatLike } from "../src/caddy-json";

test("a JSON file keeps its indent and its last newline", () => {
  expect(formatLike('{\n\t"a": 1\n}\n', { a: 2 })).toBe('{\n\t"a": 2\n}\n');
  expect(formatLike('{\n    "a": 1\n}', { a: 2 })).toBe('{\n    "a": 2\n}');
  expect(formatLike('{"a":1}\n', { a: 2 })).toBe('{"a":2}\n');
});
