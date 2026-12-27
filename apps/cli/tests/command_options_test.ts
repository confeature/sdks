// SPDX-License-Identifier: MIT

/*
 * Every command's options reach it through the real entry point, `route`
 * (#893). The other tests call the commands directly, which hid that the
 * router dropped every option before the command saw it.
 */

import { assertEquals, assertStringIncludes } from "@std/assert";
import { buildRegistry, type Leaf } from "../src/cli/commands/registry.ts";
import { ExitCode } from "../src/cli/exit.ts";
import { parseOptions } from "../src/cli/options.ts";
import { route } from "../src/cli/router.ts";
import { scratchDir } from "./scratch.ts";

const SDK_KEY = "--config-id c --environment-id e";

const UPDATE = "flag value update --config-id c --key k --environment-id e".split(" ");

/** One complete command line for each command that has a required option. */
const COMMANDS = [
  "product create --name n",
  "product create --name n --organization-id o",
  "product update --product-id p --name n",
  "product delete --product-id p --yes",
  "product delete --yes --product-id p",
  "product delete --product-id p --yes --json",
  "config ls --product-id p",
  "config create --product-id p --name n",
  "config update --config-id c --name n",
  "config delete --config-id c --yes",
  "environment ls --product-id p",
  "environment create --product-id p --name n",
  "environment update --environment-id e --name n",
  "environment delete --environment-id e --yes",
  "flag ls --config-id c",
  "flag create --config-id c --key k --name n --type boolean",
  "flag update --config-id c --key k --name n",
  "flag delete --config-id c --key k --yes",
  "flag value show --config-id c --key k --environment-id e",
  "flag value update --config-id c --key k --environment-id e --value true --reason r",
  `sdk-key ls ${SDK_KEY}`,
  `sdk-key rotate ${SDK_KEY} --yes`,
  `sdk-key delete secondary ${SDK_KEY} --yes`,
  "member ls --org-id o",
  "member invite --email a@example.com",
  "member invitation ls --org-id o",
  "member invitation rm --invitation-id i --yes",
];

/** Run `body` with no credentials, on Windows (`APPDATA`) too. */
async function loggedOut(body: () => Promise<void>): Promise<void> {
  using home = scratchDir("confeature-cli-options-");
  const names = ["XDG_CONFIG_HOME", "APPDATA"];
  const before = names.map((name) => Deno.env.get(name));
  for (const name of names) Deno.env.set(name, home.path);
  try {
    await body();
  } finally {
    names.forEach((name, i) => {
      if (before[i] === undefined) Deno.env.delete(name);
      else Deno.env.set(name, before[i]);
    });
  }
}

async function run(argv: string[]): Promise<{ code: ExitCode; err: string }> {
  const err: string[] = [];
  const io = { out: () => {}, err: (l: string) => err.push(l) };
  const code = await route(argv, buildRegistry(), io);
  return { code, err: err.join("\n") };
}

Deno.test("#893: every command gets its options from the command line", async () => {
  await loggedOut(async () => {
    for (const line of COMMANDS) {
      // Logged out: a command that has its options stops at the login check.
      // One that lost a required option, or does not know one, stops before it.
      const { code, err } = await run(line.split(" "));
      assertEquals(code, ExitCode.AUTH, `${line}: ${err}`);
      assertStringIncludes(err, "not logged in", line);
    }
  });
});

Deno.test("#893: what a command does not understand is refused, never ignored", async () => {
  const cases: [string[], string][] = [
    ["member invite --email a@example.com --org-id o".split(" "), "unknown option `--org-id`"],
    ["product create --name n --organisation-id o".split(" "), "unknown option"],
    ["product create --name n --organization-id=".split(" "), "--organization-id"],
    ["product create --name n -o x".split(" "), "unknown option `-o`"],
    ["product delete --product-id p --yes=no".split(" "), "is a switch"],
    ["product delete --product-id p --yes no".split(" "), "unexpected argument 'no'"],
    [`sdk-key rotate primary ${SDK_KEY} --yes`.split(" "), "unexpected argument 'primary'"],
    ["product delete --product-id p -y --json".split(" "), "unknown option `-y`"],
    ["product ls --org-id o".split(" "), "unknown option `--org-id`"],
    ["logout now".split(" "), "unexpected argument 'now'"],
    ["flag ls --config-id".split(" "), "`--config-id` needs a value"],
  ];
  for (const value of ["-foo", "--yes", "--json", "--api-url=https://elsewhere.example"]) {
    cases.push([[...UPDATE, "--value", value], "write `--value=<value>`"]);
    cases.push([[...UPDATE, "--value", "x", "--reason", value], "write `--reason=<value>`"]);
  }
  await loggedOut(async () => {
    for (const [argv, message] of cases) {
      const { code, err } = await run(argv);
      assertEquals(code, ExitCode.USAGE, `${argv.join(" ")}: ${err}`);
      assertStringIncludes(err, message);
    }
  });
});

Deno.test("#893: a command receives its options as typed, without the global ones", async () => {
  let received: string[] = [];
  const probe: Leaf = {
    name: "probe",
    summary: "records its arguments",
    run: (ctx) => {
      received = ctx.args;
      assertEquals(ctx.globals.outputJson, true);
      return Promise.resolve(ExitCode.OK);
    },
  };
  const registry = buildRegistry();
  registry.groups.get("flag")!.commands.set("probe", probe);
  const io = { out: () => {}, err: () => {} };

  await route(["flag", "probe", "--name", "a b", "--json", "--yes"], registry, io);

  assertEquals(received, ["--name", "a b", "--yes"]);
});

Deno.test("#893: an option in the place of a command is a usage error, never ignored", async () => {
  for (const argv of [["--bogus"], ["product", "--name", "x", "create"]]) {
    const { code, err } = await run(argv);
    assertEquals(code, ExitCode.USAGE);
    assertStringIncludes(err, "unknown command '--");
  }
});

Deno.test("#893: parseOptions keeps each value as typed", () => {
  const spec = {
    string: ["value", "organization-id"],
    boolean: ["yes"],
    repeated: ["email"],
    alias: { "org-id": "organization-id" },
    words: 1,
  } as const;
  const parse = (...args: string[]) => parseOptions(args, "t", spec);

  assertEquals(parse(), { words: [], email: [] });
  assertEquals(parse("--value", "").value, "");
  assertEquals(parse("--value=").value, "");
  assertEquals(parse("--value=-a=b").value, "-a=b");
  assertEquals(parse("--value", "-5").value, "-5");
  assertEquals(parse("--value", "a", "--value", "b").value, "b");
  assertEquals(parse("--org-id", "o")["organization-id"], "o");
  assertEquals(parse("--yes", "primary"), { words: ["primary"], email: [], yes: true });
  assertEquals(parse("--yes=false").yes, false);
  assertEquals(parse("--email", "a", "--email=b").email, ["a", "b"]);
});
