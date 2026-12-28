// SPDX-License-Identifier: MIT

import { readFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { expect, it } from "vitest";
import { readWorkflows } from "./verify-workflows.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));

// Inspect the actual cliTest container chain, not the example in its comment.
function imageVersion(source) {
  const images = [
    ...source.matchAll(
      /^  async cliTest\([^\n]+\{\s+const result = await dag\s+\.container\(\)\s+\.from\("denoland\/deno:(\d+\.\d+\.\d+)"\)$/gm,
    ),
  ];
  expect(images, "expected one pinned Dagger cliTest image").toHaveLength(1);
  return images[0][1];
}

function checkSetup(owner, workflow, job, step, version) {
  const value = step.with?.["deno-version"];
  if (value === "${{ env.DENO_VERSION }}") {
    expect(job.env?.DENO_VERSION, owner).toBeUndefined();
    expect(step.env?.DENO_VERSION, owner).toBeUndefined();
    expect(workflow.env?.DENO_VERSION, owner).toBe(version);
  } else {
    expect(value, owner).toBe(version);
  }
}

it("uses the Dagger CLI version for verification and release", () => {
  const version = imageVersion(
    readFileSync(new URL("../../dagger/src/index.ts", import.meta.url), "utf8"),
  );
  const { workflows } = readWorkflows(root);
  const setups = [];
  for (const [file, workflow] of Object.entries(workflows)) {
    for (const [name, job] of Object.entries(workflow.jobs)) {
      for (const step of job.steps ?? []) {
        if (!step.uses?.startsWith("denoland/setup-deno@")) continue;
        const owner = file + ":" + name;
        setups.push(owner);
        checkSetup(owner, workflow, job, step, version);
      }
    }
  }
  expect(setups.sort()).toEqual([
    "cli-release.yml:build",
    "sdk-publish.yml:pack-jsr",
    "sdk-publish.yml:publish-jsr",
    "verify.yml:verify",
  ]);
});
