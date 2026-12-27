// SPDX-License-Identifier: MIT
import { spawnSync } from "node:child_process";
import { mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";
import { parse } from "yaml";

const root = fileURLToPath(new URL("../../", import.meta.url));
const workflow = parse(readFileSync(join(root, ".github/workflows/sdk-publish.yml"), "utf8"));
const step = workflow.jobs["pack-hex"].steps.find((s) => s.name === "Install the pinned Hex");

function run(mode, pin = workflow.env.HEX_VERSION) {
  const dir = mkdtempSync(join(tmpdir(), "hex-install-"));
  try {
    if (mode !== "missing") {
      writeFileSync(
        join(dir, "mix"),
        `#!/bin/bash
case "$1" in
  local.hex) [[ "$*" == "local.hex 2.8.0 --force" && "$MODE" != install-failure ]] && echo ok > installed ;;
  run)
    [[ -f installed && "$2" == --no-mix-exs && "$3" == -e && "$4" == 'IO.puts(Hex.version())' ]] || exit 2
    case "$MODE" in
      stale) echo 2.6.0 ;;
      malformed) echo "unexpected output" ;;
      probe-failure) echo 2.8.0; exit 1 ;;
      *) echo 2.8.0 ;;
    esac ;;
  *) exit 2 ;;
esac
`,
        { mode: 0o700 },
      );
    }
    return spawnSync("/bin/bash", [join(root, "tools/sdk-pack/check-hex-version.sh")], {
      cwd: dir,
      env: { PATH: dir, MODE: mode, HEX_VERSION: pin },
      encoding: "utf8",
    });
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

it("installs and verifies the pack job's pinned Hex before building", () => {
  expect(step.run).toBe("bash tools/sdk-pack/check-hex-version.sh");
  expect(workflow.env.HEX_VERSION).toBe("2.8.0");
  expect(run("ok")).toMatchObject({ status: 0, stdout: "Hex 2.8.0 verified\n" });
});

it.each(["missing", "stale", "malformed", "install-failure", "probe-failure"])(
  "stops packaging on %s without echoing probe output",
  (mode) => {
    const result = run(mode);
    expect(result.status).toBeGreaterThan(0);
    expect(result.stdout).toBe("");
    expect(result.stderr).not.toContain("unexpected output");
  },
);

it("rejects a floating Hex version", () => {
  expect(run("ok", "latest").stderr).toContain("Expected an exact Hex version");
});
