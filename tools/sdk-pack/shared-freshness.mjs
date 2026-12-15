// SPDX-License-Identifier: MIT
import { spawnSync } from "node:child_process";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const shared = "@confeature/sdk-shared";
const inputs = ["src", "package.json", "tsconfig.json", "vite.config.ts"].map(
  (path) => "packages/sdk-shared/" + path,
);

function releaseInputs(root, ref) {
  const result = spawnSync("git", ["ls-tree", "-z", ref, "--", ...inputs], {
    cwd: root,
    encoding: "utf8",
  });
  if (result.status !== 0) return;
  const entries = result.stdout.split("\0").filter(Boolean);
  if (entries.length !== inputs.length) return;
  for (const path of inputs) {
    const prefix = path === inputs[0] ? "040000 tree " : "100644 blob ";
    if (!entries.some((e) => e.startsWith(prefix) && e.endsWith("\t" + path))) return;
  }
  return result.stdout;
}

/** Tag resolution runs before installation. Compare Git trees without building or fetching. */
export function sharedFreshnessProblem(root, unit, units, commit, declaredVersion) {
  if (unit.registry !== "npm") return;
  let pkg;
  try {
    pkg = JSON.parse(readFileSync(join(root, unit.path, "package.json"), "utf8"));
  } catch {
    return `unit "${unit.name}": cannot read npm package.json`;
  }
  if (pkg?.name !== unit.coordinates)
    return `unit "${unit.name}": npm package name differs from its coordinates`;
  const declarations = [pkg.dependencies, pkg.optionalDependencies, pkg.peerDependencies].filter(
    (group) => Object.hasOwn(group ?? {}, shared),
  );
  if (!declarations.length) return;
  const dependency = units.find(
    (u) => u.name === "shared" && u.registry === "npm" && u.coordinates === shared,
  );
  if (
    !dependency ||
    dependency.path !== "packages/sdk-shared" ||
    dependency.versionSource?.file !== "packages/sdk-shared/package.json" ||
    !Array.isArray(unit.after) ||
    !unit.after.includes("shared")
  )
    return `unit "${unit.name}": after must include the shared npm unit`;
  if (declarations.some((group) => group[shared] !== "workspace:^"))
    return `unit "${unit.name}": use workspace:^ for ${shared} to pack the current minimum version`;
  const version = declaredVersion(dependency, root);
  const tag = `sdk-shared-v${version}`;
  const published = releaseInputs(root, "refs/tags/" + tag);
  if (!published)
    return `Cannot verify ${tag}: fetch the release tag and check the shared build inputs`;
  const current = releaseInputs(root, commit);
  if (!current) return "Cannot read shared build inputs at the release commit";
  if (current !== published)
    return `unit "${unit.name}": stale ${shared} at ${tag}. Bump and publish shared before releasing the consumer`;
}
