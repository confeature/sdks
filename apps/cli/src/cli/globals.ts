// SPDX-License-Identifier: MIT

import { looksLikeOption } from "./options.ts";

/**
 * The global flags recognised at every level of the command tree, parsed
 * before group/leaf dispatch (contract: "Global flags").
 *
 * `--help`/`--version` short-circuit in the router; `--json`/`--profile`/
 * `--api-url` flow into the leaf via the run context.
 */
export interface Globals {
  /** `--help` / `-h`. */
  help: boolean;
  /** `--version` / `-V`. */
  version: boolean;
  /** `--json` — emit machine-readable output where a command emits data. */
  outputJson: boolean;
  /** `--profile <name>` — select a named profile (undefined name → usage error). */
  profile?: string;
  /** `--api-url <url>` — override the management API base URL (highest precedence). */
  apiUrl?: string;
}

/** Result of parsing argv: the resolved {@link Globals} plus everything else. */
export interface ParsedArgs {
  globals: Globals;
  /**
   * argv with the global flags removed, in order: the `<group> <leaf> …` path,
   * then the command's own options, which each leaf parses itself.
   */
  args: string[];
}

const SWITCHES: Record<string, "help" | "version" | "outputJson"> = {
  "--help": "help",
  "-h": "help",
  "--version": "version",
  "-V": "version",
  "--json": "outputJson",
};
/** The one switch the commands declare: no value follows it. */
const COMMAND_SWITCH = "--yes";
const OPTIONS: Record<string, "profile" | "apiUrl"> = {
  "--profile": "profile",
  "--api-url": "apiUrl",
};

/**
 * Take the global flags out of `argv` wherever they appear (C16) and return
 * the rest untouched.
 *
 * An option of the command keeps the token after it, whatever it looks like;
 * `parseOptions` then refuses one that is not a value. So `--reason "$TEXT"`
 * with a text like `--api-url=https://…` is a USAGE error: it can never choose
 * the host that receives the token (#893).
 *
 * `--json=false` turns a switch off. A `--profile` or `--api-url` with no
 * value is the empty string, which the config resolver refuses. After a bare
 * `--`, nothing is read as a global flag; the command still reads its options
 * there, the only form that worked up to 0.7.0.
 */
export function parseGlobals(argv: string[]): ParsedArgs {
  const globals: Globals = { help: false, version: false, outputJson: false };
  const args: string[] = [];

  for (let i = 0; i < argv.length; i++) {
    const token = argv[i]!;
    if (token === "--") {
      args.push(...argv.slice(i + 1));
      break;
    }
    const equals = token.indexOf("=");
    const name = equals === -1 ? token : token.slice(0, equals);
    const inline = equals === -1 ? undefined : token.slice(equals + 1);

    if (Object.hasOwn(SWITCHES, name)) {
      globals[SWITCHES[name]!] = inline !== "false";
    } else if (Object.hasOwn(OPTIONS, name)) {
      const next = argv[i + 1];
      if (inline === undefined && next !== undefined && !looksLikeOption(next)) {
        globals[OPTIONS[name]!] = next;
        i++;
      } else {
        globals[OPTIONS[name]!] = inline ?? "";
      }
    } else {
      args.push(token);
      const takesValue = looksLikeOption(token) && inline === undefined &&
        token !== COMMAND_SWITCH;
      if (takesValue && i + 1 < argv.length && argv[i + 1] !== "--") {
        args.push(argv[++i]!);
      }
    }
  }

  return { globals, args };
}
