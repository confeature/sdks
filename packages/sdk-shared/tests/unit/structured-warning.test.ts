// SPDX-License-Identifier: MIT

import { describe, expect, test, vi } from "vitest";
import { EvaluateLogBuilder } from "../../src/eval-log.ts";
import { RolloutEvaluator } from "../../src/evaluator.ts";
import {
  FormattableLogMessage,
  LoggerWrapper,
  LogLevel,
  type IConfigCatLogger,
} from "../../src/logger.ts";
import { ProjectConfig } from "../../src/project-config.ts";
import { User } from "../../src/user.ts";

const member = "member\n{KEY}$&";
const operand = "operand\n{REASON}$&";

function evaluate(logger: IConfigCatLogger, email: string, comparison: string) {
  const config = new ProjectConfig(
    {
      p: { u: "https://example.invalid", r: 0, s: "salt" },
      s: [],
      f: {
        enabled: {
          t: 0,
          i: "base",
          v: { b: true },
          r: [
            { c: [{ u: { a: "Email", c: 6, s: comparison } }], s: { i: "rule", v: { b: false } } },
          ],
        },
      },
    },
    "etag",
    0,
  );
  return new RolloutEvaluator(new LoggerWrapper(logger)).evaluate(
    config,
    "enabled",
    false,
    new User("fixture", email),
  );
}

describe("structured comparison warnings", () => {
  test.each([
    [member, "2.0.0", ["CONDITION", "KEY", "REASON", "ATTRIBUTE_NAME"], member],
    ["1.0.0", operand, ["KEY", "REASON"], operand],
    [member, operand, ["KEY", "REASON"], operand],
  ] as const)("redacts %s compared with %s", (email, comparison, names, value) => {
    const log = vi.fn<IConfigCatLogger["log"]>();
    const result = evaluate({ log }, email, comparison);
    expect(result.value).toBe(true);
    expect(result.isDefaultValue).toBe(false);
    expect(log).toHaveBeenCalledTimes(1);
    const [level, id, message, exception] = log.mock.calls[0]!;
    expect([level, id, exception]).toEqual([LogLevel.Warn, 3004, undefined]);
    expect(message).toBeInstanceOf(FormattableLogMessage);
    if (typeof message === "string") throw new Error("expected structured warning");
    expect(message.argNames).toEqual(names);
    expect(message.strings).toHaveLength(names.length + 1);
    expect(message.argValues[names.indexOf("REASON")]).toContain(value);
    expect(message.argValues[names.indexOf("KEY")]).toBe("enabled");
    const masked = message.strings!.join("[masked]");
    expect(masked).not.toMatch(/member|operand|2\.0\.0|enabled|Email/);
    expect(message.toString()).toContain(value);
    if (comparison === operand) {
      expect(masked).not.toContain("User.");
      expect(message.toString()).not.toContain(member);
    } else {
      expect(message.argValues[0]).toContain(comparison);
      expect(message.argValues[3]).toBe("Email");
      expect(masked).toContain("User.");
    }
  });

  test("skips formatting on valid and muted comparisons", () => {
    const spy = vi.spyOn(EvaluateLogBuilder.prototype, "appendUserCondition");
    try {
      const log = vi.fn();
      expect(evaluate({ log }, "1.0.0", "2.0.0").value).toBe(false);
      evaluate({ log, level: LogLevel.Off }, member, "2.0.0");
      expect(log).not.toHaveBeenCalled();
      expect(spy).not.toHaveBeenCalled();
    } finally {
      spy.mockRestore();
    }
  });

  test("a throwing sink cannot change rule selection", () => {
    expect(
      evaluate(
        {
          log() {
            throw new Error("sink");
          },
        },
        member,
        "2.0.0",
      ).value,
    ).toBe(true);
  });
});
