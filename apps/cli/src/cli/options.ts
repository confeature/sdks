// SPDX-License-Identifier: MIT

import { CliError } from "./errors.ts";
import { ExitCode } from "./exit.ts";

/** What a command accepts. Anything else on its command line is refused. */
interface OptionSpec<S extends string, B extends string, R extends string> {
  /** Options with a value: `--name x` or `--name=x`. Repeated, the last wins. */
  string?: readonly S[];
  /** Switches: `--yes`, or `--yes=true` / `--yes=false`. */
  boolean?: readonly B[];
  /** Options with a value that may be given several times; all are kept. */
  repeated?: readonly R[];
  /** Another spelling → the option it stands for. */
  alias?: Record<string, S>;
  /** How many words without a dash the command takes. Default 0. */
  words?: number;
}

type Options<S extends string, B extends string, R extends string> =
  & { [K in S]?: string }
  & { [K in B]?: boolean }
  & { [K in R]: string[] }
  & { words: string[] };

/**
 * Whether a token reads as an option rather than as a value. A negative number
 * and a lone `-` are values.
 */
export function looksLikeOption(token: string): boolean {
  return /^-./.test(token) && !/^-\.?\d/.test(token);
}

/**
 * Parse a command's own options, strictly: an unknown option, an option with
 * no value, a switch with a strange value and an extra word are USAGE errors.
 *
 * Ignoring any of them runs the command without what the person typed: a
 * product or an invitation in another organization, an empty flag value live,
 * a deletion confirmed by `--yes=no` (#893). `--name ""` and `--name=` both
 * give the empty string, which each command judges itself.
 */
export function parseOptions<
  const S extends string = never,
  const B extends string = never,
  const R extends string = never,
>(args: string[], command: string, spec: OptionSpec<S, B, R>): Options<S, B, R> {
  const refuse = (message: string) => new CliError(`${command}: ${message}`, ExitCode.USAGE);
  const parsed: Record<string, string | boolean | string[]> = { words: [] };
  for (const name of spec.repeated ?? []) parsed[name] = [];
  const has = (names: readonly string[] | undefined, name: string) =>
    names?.includes(name) ?? false;

  for (let i = 0; i < args.length; i++) {
    const token = args[i]!;
    if (!looksLikeOption(token)) {
      const words = parsed.words as string[];
      if (words.length === (spec.words ?? 0)) throw refuse(`unexpected argument '${token}'.`);
      words.push(token);
      continue;
    }
    const [, typed, inline] = /^([^=]+)(?:=([\s\S]*))?$/.exec(token) ?? [, token, undefined];
    const bare = typed!.startsWith("--") ? typed!.slice(2) : "";
    const name = Object.hasOwn(spec.alias ?? {}, bare) ? spec.alias![bare]! : bare;

    if (has(spec.boolean, name)) {
      if (inline !== undefined && inline !== "true" && inline !== "false") {
        throw refuse(`\`${typed}\` is a switch: write \`${typed}\` alone to turn it on.`);
      }
      parsed[name] = inline !== "false";
      continue;
    }
    if (!has(spec.string, name) && !has(spec.repeated, name)) {
      throw refuse(`unknown option \`${typed}\`.`);
    }
    let value = inline;
    if (value === undefined) {
      value = args[++i];
      if (value === undefined || looksLikeOption(value)) {
        throw refuse(
          `\`${typed}\` needs a value. If it starts with a dash, write \`${typed}=<value>\`.`,
        );
      }
    }
    if (has(spec.repeated, name)) (parsed[name] as string[]).push(value);
    else parsed[name] = value;
  }
  return parsed as Options<S, B, R>;
}
