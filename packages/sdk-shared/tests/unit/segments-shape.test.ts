import { expect, test } from "vitest";
import { type IConfig, isConfigShape, UserComparator } from "../../src/index.ts";

const withoutSegments: IConfig = { p: { u: "", r: 0, s: "" }, f: {} };
const segmentCount = (config: IConfig) => (config.s ?? []).length;
const config = (rule: unknown) => ({ ...withoutSegments, s: [{ n: "group", r: [rule] }] });

test("missing segments need no normalization", () => {
  expect(isConfigShape(Object.freeze(withoutSegments))).toBe(true);
  expect(segmentCount(withoutSegments)).toBe(0);
  expect(isConfigShape({ ...withoutSegments, s: [{ n: "group", r: [] }] })).toBe(true);
});

test.each(Object.values(UserComparator))("comparator %i requires its wire operand", (c) => {
  const operand = [6, 7, 8, 9, 20, 21, 28, 29].includes(c)
    ? { s: "1.2.3" }
    : [10, 11, 12, 13, 14, 15, 18, 19].includes(c)
      ? { d: 0 }
      : { l: ["one"] };
  const rule = { a: "Country", c };
  expect(isConfigShape(config({ ...rule, ...operand }))).toBe(true);
  expect(isConfigShape(config(rule))).toBe(false);
});

test.each([null, {}, { n: 1, r: [] }, { n: "group" }, { n: "group", r: null }])(
  "rejects malformed segment %j",
  (segment) => {
    expect(isConfigShape({ ...withoutSegments, s: [segment] })).toBe(false);
  },
);

test.each([
  null,
  { a: 1, c: 0, l: [] },
  { a: "a", c: -1, l: [] },
  { a: "a", c: 36, l: [] },
  { a: "a", c: 1.5, l: [] },
  { a: "a", c: 0, l: ["one", null] },
  { a: "a", c: 10, d: Infinity },
  { a: "a", c: 28, s: false },
])("rejects malformed segment condition %j", (rule) => {
  expect(isConfigShape(config(rule))).toBe(false);
});
