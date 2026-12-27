// SPDX-License-Identifier: MIT

import { assertEquals } from "@std/assert";
import { parseGlobals } from "../src/cli/globals.ts";

// C16 — `--json` is accepted wherever it appears and is parsed out of the path.
Deno.test("C16: --json parsed regardless of position", () => {
  const before = parseGlobals(["--json", "flag", "ls"]);
  assertEquals(before.globals.outputJson, true);
  assertEquals(before.args, ["flag", "ls"]);

  const after = parseGlobals(["flag", "ls", "--json"]);
  assertEquals(after.globals.outputJson, true);
  assertEquals(after.args, ["flag", "ls"]);

  const interleaved = parseGlobals(["flag", "--json", "ls"]);
  assertEquals(interleaved.globals.outputJson, true);
  assertEquals(interleaved.args, ["flag", "ls"]);
});

// Global flags are separated from the command path (precedence at parse time).
Deno.test("global flags are removed from the command path", () => {
  const parsed = parseGlobals([
    "--profile",
    "selfhost",
    "--api-url",
    "https://confeature.internal.example",
    "whoami",
  ]);
  assertEquals(parsed.globals.profile, "selfhost");
  assertEquals(parsed.globals.apiUrl, "https://confeature.internal.example");
  assertEquals(parsed.args, ["whoami"]);
});

// Short aliases resolve to their long forms.
Deno.test("short aliases -h/-V resolve to help/version", () => {
  assertEquals(parseGlobals(["-h"]).globals.help, true);
  assertEquals(parseGlobals(["-V"]).globals.version, true);
});

// Defaults when no global flags are present.
Deno.test("defaults: no global flags set", () => {
  const parsed = parseGlobals(["flag", "ls"]);
  assertEquals(parsed.globals.help, false);
  assertEquals(parsed.globals.version, false);
  assertEquals(parsed.globals.outputJson, false);
  assertEquals(parsed.globals.profile, undefined);
  assertEquals(parsed.globals.apiUrl, undefined);
});

// #893 — the command's own options are not global flags: they stay, in order.
Deno.test("#893: the command's own options are left in place, in order", () => {
  const parsed = parseGlobals([
    "--json",
    "flag",
    "value",
    "update",
    "--key",
    "dark",
    "--api-url=https://api.example",
    "--value=-5",
    "--reason",
    "",
    "--yes",
  ]);
  assertEquals(parsed.globals.outputJson, true);
  assertEquals(parsed.globals.apiUrl, "https://api.example");
  assertEquals(parsed.args, [
    "flag",
    "value",
    "update",
    "--key",
    "dark",
    "--value=-5",
    "--reason",
    "",
    "--yes",
  ]);
});

Deno.test("#893: after a bare --, every token goes to the command", () => {
  const parsed = parseGlobals(["product", "create", "--", "--name", "--json"]);
  assertEquals(parsed.globals.outputJson, false);
  assertEquals(parsed.args, ["product", "create", "--name", "--json"]);
});

Deno.test("a switch can be turned off, and an option without its value is empty", () => {
  assertEquals(parseGlobals(["--json=false"]).globals.outputJson, false);
  assertEquals(parseGlobals(["--api-url", "--json"]).globals.apiUrl, "");
  assertEquals(parseGlobals(["whoami", "--profile"]).globals.profile, "");
});
