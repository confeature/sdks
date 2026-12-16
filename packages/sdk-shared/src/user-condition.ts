// SPDX-License-Identifier: MIT

import {
  attributeAsNumber,
  attributeAsSemVer,
  attributeAsStringArray,
  attributeAsText,
  attributeAsUnixTimeSeconds,
  comparisonValueAsNumber,
  comparisonValueAsSemVer,
  comparisonValueAsUnixTimeSeconds,
  evaluateArrayContainsAnyOf,
  evaluateDateTimeRelation,
  evaluateNumberRelation,
  evaluateSemVerIsOneOf,
  evaluateSemVerRelation,
  evaluateSensitiveArrayContainsAnyOf,
  evaluateSensitiveTextEquals,
  evaluateSensitiveTextIsOneOf,
  evaluateSensitiveTextSliceEqualsAnyOf,
  evaluateTextContainsAnyOf,
  evaluateTextEquals,
  evaluateTextIsOneOf,
  evaluateTextSliceEqualsAnyOf,
} from "./comparators.ts";
import { type IUserCondition, UserComparator } from "./config-json.ts";
import type { ConditionOutcome, EvaluateContext } from "./evaluator.ts";
import type { LoggerWrapper } from "./logger.ts";
import type { getUserAttribute } from "./user.ts";

type Attribute = NonNullable<ReturnType<typeof getUserAttribute>>;

export function compareUserAttribute(
  condition: IUserCondition,
  attrValue: Attribute,
  contextSalt: string,
  ctx: EvaluateContext,
  logger: LoggerWrapper,
): ConditionOutcome {
  const { configSalt } = ctx;
  const cmp = condition.c;
  const list = condition.l ?? [];
  const sv = condition.s ?? "";

  switch (cmp) {
    case UserComparator.TextEquals:
    case UserComparator.TextNotEquals:
      return evaluateTextEquals(
        attributeAsText(attrValue),
        sv,
        cmp === UserComparator.TextNotEquals,
      );
    case UserComparator.SensitiveTextEquals:
    case UserComparator.SensitiveTextNotEquals:
      return evaluateSensitiveTextEquals(
        attributeAsText(attrValue),
        sv,
        configSalt,
        contextSalt,
        cmp === UserComparator.SensitiveTextNotEquals,
      );
    case UserComparator.TextIsOneOf:
    case UserComparator.TextIsNotOneOf:
      return evaluateTextIsOneOf(
        attributeAsText(attrValue),
        list,
        cmp === UserComparator.TextIsNotOneOf,
      );
    case UserComparator.SensitiveTextIsOneOf:
    case UserComparator.SensitiveTextIsNotOneOf:
      return evaluateSensitiveTextIsOneOf(
        attributeAsText(attrValue),
        list,
        configSalt,
        contextSalt,
        cmp === UserComparator.SensitiveTextIsNotOneOf,
      );
    case UserComparator.TextStartsWithAnyOf:
    case UserComparator.TextNotStartsWithAnyOf:
      return evaluateTextSliceEqualsAnyOf(
        attributeAsText(attrValue),
        list,
        true,
        cmp === UserComparator.TextNotStartsWithAnyOf,
      );
    case UserComparator.SensitiveTextStartsWithAnyOf:
    case UserComparator.SensitiveTextNotStartsWithAnyOf:
      return evaluateSensitiveTextSliceEqualsAnyOf(
        attributeAsText(attrValue),
        list,
        configSalt,
        contextSalt,
        true,
        cmp === UserComparator.SensitiveTextNotStartsWithAnyOf,
      );
    case UserComparator.TextEndsWithAnyOf:
    case UserComparator.TextNotEndsWithAnyOf:
      return evaluateTextSliceEqualsAnyOf(
        attributeAsText(attrValue),
        list,
        false,
        cmp === UserComparator.TextNotEndsWithAnyOf,
      );
    case UserComparator.SensitiveTextEndsWithAnyOf:
    case UserComparator.SensitiveTextNotEndsWithAnyOf:
      return evaluateSensitiveTextSliceEqualsAnyOf(
        attributeAsText(attrValue),
        list,
        configSalt,
        contextSalt,
        false,
        cmp === UserComparator.SensitiveTextNotEndsWithAnyOf,
      );
    case UserComparator.TextContainsAnyOf:
    case UserComparator.TextNotContainsAnyOf:
      return evaluateTextContainsAnyOf(
        attributeAsText(attrValue),
        list,
        cmp === UserComparator.TextNotContainsAnyOf,
      );
    default:
      return compareTypedAttribute(condition, attrValue, contextSalt, ctx, logger);
  }
}

function compareTypedAttribute(
  condition: IUserCondition,
  attrValue: Attribute,
  contextSalt: string,
  ctx: EvaluateContext,
  logger: LoggerWrapper,
): ConditionOutcome {
  const attrName = condition.a;
  const { configSalt } = ctx;
  const cmp = condition.c;
  const list = condition.l ?? [];
  const sv = condition.s ?? "";
  const dv = condition.d ?? 0;

  switch (cmp) {
    case UserComparator.SemVerIsOneOf:
    case UserComparator.SemVerIsNotOneOf: {
      const r = attributeAsSemVer(attrName, attrValue);
      return r.ok
        ? evaluateSemVerIsOneOf(r.value, list, cmp === UserComparator.SemVerIsNotOneOf)
        : invalidAttribute(logger, ctx, r.error);
    }
    case UserComparator.SemVerLess:
    case UserComparator.SemVerLessOrEquals:
    case UserComparator.SemVerGreater:
    case UserComparator.SemVerGreaterOrEquals: {
      // configcat-common validates the CONFIG comparison value BEFORE the
      // user attribute (#509): a malformed operand wins even when the
      // attribute is also malformed.
      const cv = comparisonValueAsSemVer(sv);
      if (!cv.ok) return invalidComparisonValue(logger, ctx, cv.error);
      const r = attributeAsSemVer(attrName, attrValue);
      return r.ok
        ? evaluateSemVerRelation(r.value, cmp, sv)
        : invalidAttribute(logger, ctx, r.error);
    }
    case UserComparator.NumberEquals:
    case UserComparator.NumberNotEquals:
    case UserComparator.NumberLess:
    case UserComparator.NumberLessOrEquals:
    case UserComparator.NumberGreater:
    case UserComparator.NumberGreaterOrEquals: {
      const cv = comparisonValueAsNumber(condition.d);
      if (!cv.ok) return invalidComparisonValue(logger, ctx, cv.error);
      const r = attributeAsNumber(attrName, attrValue);
      return r.ok
        ? evaluateNumberRelation(r.value, cmp, dv)
        : invalidAttribute(logger, ctx, r.error);
    }
    case UserComparator.DateTimeBefore:
    case UserComparator.DateTimeAfter: {
      const cv = comparisonValueAsUnixTimeSeconds(condition.d);
      if (!cv.ok) return invalidComparisonValue(logger, ctx, cv.error);
      const r = attributeAsUnixTimeSeconds(attrName, attrValue);
      return r.ok
        ? evaluateDateTimeRelation(r.value, dv, cmp === UserComparator.DateTimeBefore)
        : invalidAttribute(logger, ctx, r.error);
    }
    case UserComparator.ArrayContainsAnyOf:
    case UserComparator.ArrayNotContainsAnyOf: {
      const r = attributeAsStringArray(attrName, attrValue);
      return r.ok
        ? evaluateArrayContainsAnyOf(r.value, list, cmp === UserComparator.ArrayNotContainsAnyOf)
        : invalidAttribute(logger, ctx, r.error);
    }
    case UserComparator.SensitiveArrayContainsAnyOf:
    case UserComparator.SensitiveArrayNotContainsAnyOf: {
      const r = attributeAsStringArray(attrName, attrValue);
      return r.ok
        ? evaluateSensitiveArrayContainsAnyOf(
            r.value,
            list,
            configSalt,
            contextSalt,
            cmp === UserComparator.SensitiveArrayNotContainsAnyOf,
          )
        : invalidAttribute(logger, ctx, r.error);
    }
    default:
      return { error: `unknown comparator ${String(cmp)}` };
  }
}

/**
 * Surface a typed-attribute conversion failure (bad semver / number /
 * datetime / array) — record the error for FR-016 AND emit the WARN 3004 that
 * ConfigCat logs per such rule (the rule is then ignored). `error` is the
 * `cannot evaluate, the User.<attr> attribute is invalid (<reason>)` message;
 * we split out the attribute + reason for the WARN.
 */
function invalidAttribute(
  logger: LoggerWrapper,
  ctx: EvaluateContext,
  error: string,
): ConditionOutcome {
  ctx.state.errorMessage ??= error;
  const m = /^cannot evaluate, the User\.(.+?) attribute is invalid \((.+)\)$/u.exec(error);
  if (m) {
    logger.userObjectAttributeIsInvalid(ctx.key, m[1]!, m[2]!);
  }
  return { error };
}

/**
 * Surface a malformed CONFIG comparison value (#509). configcat-common
 * validates the operand before the user attribute for the semver / number /
 * datetime comparators; a malformed operand is reported with a distinct WARN
 * 3004 (NO "please check the User.<attr>…" suffix, unlike the
 * user-attribute path) and the rule is ignored. `error` is the
 * `comparison value '<v>' is invalid (<reason>)` message; we split out the
 * value + reason for the WARN.
 */
function invalidComparisonValue(
  logger: LoggerWrapper,
  ctx: EvaluateContext,
  error: string,
): ConditionOutcome {
  ctx.state.errorMessage ??= error;
  logger.comparisonValueIsInvalid(ctx.key, error);
  return { error };
}
