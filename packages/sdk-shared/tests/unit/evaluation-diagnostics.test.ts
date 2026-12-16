// SPDX-License-Identifier: MIT
import { expect, test, vi } from "vitest";
import { RolloutEvaluator } from "../../src/evaluator.ts";
import {
  FormattableLogMessage,
  LoggerWrapper,
  LogLevel,
  createConsoleLogger,
} from "../../src/logger.ts";
import { ProjectConfig } from "../../src/project-config.ts";
import type { IConfig, ISetting } from "../../src/config-json.ts";

const config = (f: IConfig["f"]) =>
  new ProjectConfig({ p: { u: "", r: 0, s: "" }, s: [], f }, null, 0);
const requires = (key: string): ISetting => ({
  i: "rule",
  t: 0,
  v: { b: true },
  r: [{ c: [{ p: { f: key, c: 0, v: { b: true } } }], s: { i: "match", v: { b: false } } }],
});
const failures = [
  [ProjectConfig.empty(), 1000, "Config JSON is not present", undefined],
  [
    config({ other: { i: "other", r: [], t: 0, v: { b: true } } }),
    1001,
    "the key was not found in config JSON",
    undefined,
  ],
  [
    config({ flag: { i: "int", r: [], t: 2, v: { i: 5 } } }),
    1002,
    "TypeError: The type of a setting must match the type of the specified default value",
    TypeError,
  ],
  [
    config({ flag: requires("b"), b: requires("flag") }),
    1002,
    "Error: Circular dependency detected",
    Error,
  ],
] as const;
for (const [cfg, id, phrase, kind] of failures) {
  test(phrase, () => {
    const log = vi.fn(),
      hook = vi.fn();
    const result = new RolloutEvaluator(new LoggerWrapper({ log }, hook)).evaluate(
      cfg,
      "flag",
      false,
    );
    expect(result).toMatchObject({
      value: false,
      isDefaultValue: true,
      errorMessage: expect.stringContaining(phrase),
    });
    expect(result.errorMessage).not.toContain("other");
    if (kind) {
      expect(result.errorException?.constructor).toBe(kind);
      expect(result.errorMessage).toBe(String(result.errorException));
    } else expect(result.errorException).toBeUndefined();
    expect(log).toHaveBeenCalledTimes(1);
    const [level, event, message] = log.mock.calls[0]!;
    expect([level, event]).toEqual([LogLevel.Error, id]);
    expect(message).toBeInstanceOf(FormattableLogMessage);
    expect(message.strings.join("")).not.toContain("'flag'");
    expect(message.argNames).toContain("KEY");
    expect(hook).toHaveBeenCalledTimes(1);
    const muted = new RolloutEvaluator(
      new LoggerWrapper({ level: LogLevel.Off, log }, hook),
    ).evaluate(cfg, "flag", false);
    expect(muted.errorMessage).toBe(result.errorMessage);
    expect(muted.errorException?.constructor).toBe(result.errorException?.constructor);
    expect(log).toHaveBeenCalledTimes(1);
    expect(hook).toHaveBeenCalledTimes(1);
  });
}
test("untrusted strings cannot create additional console lines or expose fallback text", () => {
  const sink = vi.spyOn(console, "error").mockImplementation(() => {});
  try {
    const evaluator = new RolloutEvaluator(
      new LoggerWrapper(createConsoleLogger(LogLevel.Error, "")),
    );
    const details = evaluator.evaluate(config({}), "flag\nnext", "private-default");
    expect(details.value).toBe("private-default");
    expect(details.errorMessage).not.toContain("private-default");
    expect(sink).toHaveBeenCalledTimes(1);
    expect(sink.mock.calls[0]!.join("")).not.toMatch(/[\r\n]|private-default/);
  } finally {
    sink.mockRestore();
  }
});
