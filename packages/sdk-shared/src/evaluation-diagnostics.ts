// SPDX-License-Identifier: MIT
import type { SettingType } from "./config-json.ts";
import { FormattableLogMessage, LogLevel, type LoggerWrapper } from "./logger.ts";

const names = ["Boolean", "String", "Int", "Double"] as const;
type Failure = { id: 1000 | 1001 } | { id: 1002; exception: Error; cycle?: string };

export function wrongDefault(type: SettingType, fallback: unknown): TypeError {
  const setting = names[type];
  return new TypeError(
    "The type of a setting must match the type of the specified default value. " +
      `Setting's type was ${setting} but the default value's type was ${typeof fallback}. ` +
      `Please use a default value which corresponds to the setting type ${setting}.`,
  );
}

// Only scalar, non-string defaults are safe to include in rendered diagnostics.
export function diagnose(
  logger: LoggerWrapper,
  key: string,
  fallback: unknown,
  failure: Failure,
): [string, Error?] {
  const value =
    typeof fallback === "boolean" || typeof fallback === "number" || fallback === null
      ? String(fallback)
      : "[redacted]";
  if (failure.id === 1002) {
    const { exception } = failure;
    const text = exception.toString();
    if (failure.cycle !== undefined) {
      logger.circularDependency(key, failure.cycle);
      return [text, exception];
    }
    if (!logger.isEnabled(LogLevel.Error)) return [text, exception];
    // Expose only the SDK-generated type explanation. Keep the caller stack
    // and the original details object out of custom sinks and hooks.
    const cause = new TypeError(exception.message);
    delete cause.stack;
    logger.evaluationFailure(
      1002,
      new FormattableLogMessage(
        ["METHOD_NAME", "KEY", "DEFAULT_PARAM_NAME", "DEFAULT_PARAM_VALUE"],
        ["evaluate", key, "defaultValue", value],
        ["Failed to execute ", " for setting '", "'. Returning the `", "` parameter: '", "'."],
      ),
      cause,
    );
    return [text, exception];
  }
  const missing = failure.id === 1001;
  const message = new FormattableLogMessage(
    ["KEY", "DEFAULT_PARAM_NAME", "DEFAULT_PARAM_VALUE"],
    [key, "defaultValue", value],
    [
      missing
        ? "Failed to evaluate setting '"
        : "Config JSON is not present when evaluating setting '",
      missing ? "' (the key was not found in config JSON). Returning the `" : "'. Returning the `",
      "` parameter that you specified in your application: '",
      "'.",
    ],
  );
  const text = message.toString();
  logger.evaluationFailure(failure.id, message);
  return [text];
}
