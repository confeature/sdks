#!/usr/bin/env node
// SPDX-License-Identifier: MIT

/**
 * Whether a release tag may publish, and what it publishes.
 *
 *   node tools/sdk-pack/resolve-publish.mjs --tag sdk-node-v0.1.0      a release
 *   node tools/sdk-pack/resolve-publish.mjs --unit node                a dry run
 *
 * The one place that decision is made. `sdk-publish.yml`'s setup job runs it,
 * and so does the `/release` skill before it pushes a tag. Nothing else may
 * re-check a tag, a version or a gate.
 *
 * The publish table is `publish[]` in `dagger/sdk-manifest.json`: one unit per
 * releasable package. A tag is `tagFormat` from that file, `sdk-<name>-v<semver>`.
 * It is refused, before any job that can reach a credential, when:
 *   - it is not shaped as `tagFormat` (strict regex, semver without build metadata),
 *     or a dry run's `--version` is not that semver;
 *   - it names no unit;
 *   - the unit's registry is `none`, or it is `blockedBy` an open issue;
 *   - the unit's gate is `pending` (nothing ships without a gate);
 *   - its version differs from the one the unit's `versionSource` declares;
 *   - (tag mode) an npm runtime consumer of sdk-shared lacks the release order,
 *     workspace minimum or matching build inputs at the shared version tag;
 *   - (tag mode) a unit listed in `after` is not on its registry at the version
 *     this commit declares for it, read-only;
 *   - (tag mode) the commit is not an ancestor of main (`--main-ref`, required);
 *   - the manifest's JSR entries break any rule of jsr-unit.mjs (#935): a unit
 *     with a `registry: "jsr"` entry of its name also publishes to JSR, from
 *     the same tag at the same version, and `jsr` names that package.
 *
 * Every value it emits comes from the matching unit, never from a substring of
 * the tag, and is checked against a safe character set, so a workflow can pass
 * it through `env:` without interpreting it.
 *
 * It runs from the tagged commit, so it is a guard against mistakes, not a
 * security boundary. The boundary is the tag ruleset and `/release`.
 *
 * Output: `key=value` lines appended to $GITHUB_OUTPUT when it is set, and one
 * JSON object on stdout. Refusals are one line on stderr.
 * Exit codes: 0 accepted, 1 refused, 2 usage error or unreadable input.
 *
 * Zero dependencies on purpose: it runs before `pnpm install`.
 */

import { spawnSync } from "node:child_process";
import { appendFileSync, readFileSync } from "node:fs";
import { join, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isEntry } from "../lib/is-entry.mjs";
import { matchesPomCoordinates } from "./check-maven-release.mjs";
import {
  declaresGoModule,
  GO_OPENFEATURE_DIR,
  GO_SDK_MODULE,
  requiredGoSdkVersion,
} from "./go-module-release.mjs";
import { sharedFreshnessProblem } from "./shared-freshness.mjs";
import { JSR, jsrProblems } from "./jsr-unit.mjs";
import { readXmlIdentity } from "./xml-identity.mjs";

export const MANIFEST = "dagger/sdk-manifest.json";

/** Semver core plus an optional pre-release, no leading zeros, no build metadata. */
const SEMVER =
  "(?:0|[1-9]\\d*)\\.(?:0|[1-9]\\d*)\\.(?:0|[1-9]\\d*)(?:-[0-9A-Za-z-]+(?:\\.[0-9A-Za-z-]+)*)?";

/** What an emitted value may contain. Anything else is refused, not escaped. */
const SAFE = /^[A-Za-z0-9@/._:{}+-]*$/;

export class Refusal extends Error {}

/** Input the resolver cannot read or parse: exit 2, never a refusal of the tag. */
export class InputError extends Error {}

/** The tag regex built from `tagFormat`. Only `{name}` and `{version}` are placeholders. */
export function tagRegex(tagFormat) {
  if (
    typeof tagFormat !== "string" ||
    !tagFormat.includes("{name}") ||
    !tagFormat.includes("{version}")
  )
    throw new Refusal(`${MANIFEST}: tagFormat must contain {name} and {version}`);
  const escaped = tagFormat.replace(/[.*+?^$()|[\]\\]/g, "\\$&");
  return new RegExp(
    `^${escaped.replace("{name}", "(?<name>[a-z][a-z0-9]*(?:-[a-z0-9]+)*)").replace("{version}", `(?<version>${SEMVER})`)}$`,
  );
}

/** Fill a `{version}` template (a release or mirror tag). */
export function fill(template, version) {
  return template.replaceAll("{version}", version);
}

/** The version a unit declares at this commit, or the tag's for `versionSource: "tag"`. */
export function declaredVersion(unit, root, tagVersion) {
  const src = unit.versionSource;
  if (src === "tag") {
    if (tagVersion === undefined)
      throw new Refusal(
        `unit "${unit.name}" takes its version from the tag; a dry run needs --version`,
      );
    return tagVersion;
  }
  if (
    src === null ||
    typeof src !== "object" ||
    typeof src.file !== "string" ||
    typeof src.pattern !== "string"
  )
    throw new Refusal(`unit "${unit.name}": versionSource must be "tag" or { file, pattern }`);
  let text;
  try {
    text = readFileSync(join(root, src.file), "utf8");
  } catch (e) {
    throw new InputError(`unit "${unit.name}": cannot read ${src.file} (${e.code ?? e.message})`, {
      cause: e,
    });
  }
  const matches = [...text.matchAll(new RegExp(src.pattern, "gm"))];
  if (matches.length !== 1)
    throw new Refusal(
      `unit "${unit.name}": ${src.file} must declare the version exactly once (found ${matches.length})`,
    );
  const version = matches[0][1];
  if (!new RegExp(`^${SEMVER}$`).test(version ?? ""))
    throw new Refusal(
      `unit "${unit.name}": ${src.file} declares "${version}", which is not semver`,
    );
  return version;
}

/** The gate a unit runs: `{ gate: "test", daggerFn }` or `{ gate: "skip" }`. */
export function gateOf(unit, roster) {
  if (typeof unit.gateFn === "string") return { gate: "test", daggerFn: unit.gateFn };
  const entry = roster.find((s) => s?.name === unit.gate);
  if (!entry)
    throw new Refusal(`unit "${unit.name}": gate "${unit.gate}" is not in the .sdks roster`);
  if (entry.status === "covered") {
    if (typeof entry.daggerFn !== "string" || entry.daggerFn === "")
      throw new Refusal(`unit "${unit.name}": covered gate "${entry.name}" has no daggerFn`);
    return { gate: "test", daggerFn: entry.daggerFn };
  }
  if (entry.status === "exempt") return { gate: "skip" };
  if (entry.status === "pending")
    throw new Refusal(`unit "${unit.name}": its gate is pending — nothing ships without a gate`);
  throw new Refusal(`unit "${unit.name}": unknown gate status "${entry.status}"`);
}

/** Where a dependency is looked for. Only registries that `after` is used with. */
export function registryUrl(unit, version) {
  if (unit.registry === "npm")
    return `https://registry.npmjs.org/${unit.coordinates.replace("/", "%2f")}/${encodeURIComponent(version)}`;
  if (unit.registry === "maven") {
    const artifact = /^io\.confeature:([a-z][a-z0-9]*(?:-[a-z0-9]+)*)$/.exec(unit.coordinates)?.[1];
    if (artifact && new RegExp(`^${SEMVER}$`).test(version)) {
      return `https://maven.confeature.io/io/confeature/${artifact}/${version}/${artifact}-${version}.pom`;
    }
  }
  if (
    unit.registry === "nuget" &&
    typeof unit.coordinates === "string" &&
    unit.coordinates.length <= 100 &&
    /^[A-Za-z0-9]+(?:[._-][A-Za-z0-9]+)*$/.test(unit.coordinates) &&
    new RegExp(`^${SEMVER}$`).test(version)
  ) {
    const id = unit.coordinates.toLowerCase();
    return `https://api.nuget.org/v3-flatcontainer/${id}/${version.toLowerCase()}/${id}.nuspec`;
  }
  if (
    unit.registry === "go" &&
    unit.coordinates === GO_SDK_MODULE &&
    new RegExp(`^${SEMVER}$`).test(version)
  ) {
    return `https://proxy.golang.org/${unit.coordinates}/@v/v${version}.mod`;
  }
  if (
    unit.registry === "rubygems" &&
    unit.coordinates === "confeature" &&
    new RegExp(`^${SEMVER}$`).test(version)
  ) {
    return `https://rubygems.org/api/v2/rubygems/confeature/versions/${version}.json?platform=ruby`;
  }
  return null;
}

/** A read-only lookup with identity checks when a dependency manifest is expected. */
export async function httpExists(url, dependency, fetcher = fetch) {
  let res;
  let accept = "application/json";
  if (dependency?.registry === "go") accept = "text/plain";
  if (dependency?.registry === "maven" || dependency?.registry === "nuget")
    accept = "application/xml";
  try {
    res = await fetcher(url, {
      method: "GET",
      headers: { accept },
      redirect: "error",
    });
  } catch {
    throw new Refusal(`cannot reach ${url}`);
  }
  if (res.status === 200) {
    if (!dependency) return true;
    const manifest = await res.text();
    if (dependency.registry === "go") {
      if (!declaresGoModule(manifest, dependency.coordinates))
        throw new Refusal(`${url} did not identify the expected Go module`);
    } else if (dependency.registry === "rubygems") {
      let version;
      try {
        version = JSON.parse(manifest);
      } catch {
        throw new Refusal(`${url} returned invalid RubyGems metadata`);
      }
      if (
        version?.name !== dependency.coordinates ||
        version.version !== dependency.version ||
        version.platform !== "ruby" ||
        version.yanked !== false ||
        typeof version.sha !== "string" ||
        !/^[0-9a-f]{64}$/.test(version.sha)
      ) {
        throw new Refusal(`${url} did not identify the expected active Ruby gem`);
      }
    } else if (dependency.registry === "nuget") {
      const identity = readXmlIdentity(
        manifest,
        ["package", "metadata"],
        new Set(["id", "version"]),
      );
      if (
        identity?.get("id")?.trim().toLowerCase() !== dependency.coordinates.toLowerCase() ||
        identity?.get("version")?.trim().toLowerCase() !== dependency.version.toLowerCase()
      ) {
        throw new Refusal(`${url} did not identify the expected NuGet package`);
      }
    } else if (!matchesPomCoordinates(manifest, dependency.coordinates, dependency.version)) {
      throw new Refusal(`${url} did not identify the expected Maven project`);
    }
    return true;
  }
  if (res.status === 404) return false;
  throw new Refusal(`${url} answered ${res.status}`);
}

function prerequisiteVersion(unit, dependency, root) {
  const go = unit.path === GO_OPENFEATURE_DIR && dependency.coordinates === GO_SDK_MODULE;
  const ruby = unit.name === "openfeature-ruby" && dependency.registry === "rubygems";
  if (!go && !ruby) return declaredVersion(dependency, root, undefined);
  const path = go
    ? `${GO_OPENFEATURE_DIR}/go.mod`
    : "apps/sdk-ruby-openfeature/confeature-openfeature.gemspec";
  let text;
  try {
    text = readFileSync(join(root, path), "utf8");
  } catch (e) {
    throw new InputError(`unit "${unit.name}": cannot read ${path} (${e.code ?? e.message})`, {
      cause: e,
    });
  }
  if (go) {
    const version = requiredGoSdkVersion(text);
    if (!new RegExp(`^${SEMVER}$`).test(version ?? ""))
      throw new Refusal(
        `unit "${unit.name}": ${path} must require one version of ${GO_SDK_MODULE}`,
      );
    return version;
  }

  const declarations = [...text.matchAll(/^  spec\.add_dependency "confeature", "([^"]+)"$/gm)];
  const pin = declarations[0]?.[1];
  if (declarations.length !== 1 || !new RegExp(`^= ${SEMVER}$`).test(pin))
    throw new Refusal(`unit "${unit.name}": ${path} must pin one exact confeature gem version`);
  return pin.slice(2);
}

async function verifyPrerequisites(unit, units, root, exists) {
  for (const name of unit.after ?? []) {
    const dependency = units.find((candidate) => candidate?.name === name);
    if (!dependency)
      throw new Refusal(`unit "${unit.name}": after names "${name}", which is not a unit`);
    const version = prerequisiteVersion(unit, dependency, root);
    const url = registryUrl(dependency, version);
    if (url === null)
      throw new Refusal(
        `unit "${unit.name}": cannot check "${name}" on registry ${dependency.registry}`,
      );
    const identity = ["maven", "nuget", "go", "rubygems"].includes(dependency.registry)
      ? { registry: dependency.registry, coordinates: dependency.coordinates, version }
      : undefined;
    if (!(await exists(url, identity)))
      throw new Refusal(
        `unit "${unit.name}" must follow ${dependency.coordinates}@${version}, which is not published yet`,
      );
  }
}

/** True when `commit` is an ancestor of `mainRef` in the repository at `root`. */
export function onMain(root, commit, mainRef) {
  const r = spawnSync("git", ["merge-base", "--is-ancestor", commit, mainRef], {
    cwd: root,
    encoding: "utf8",
  });
  if (r.status === 0) return true;
  if (r.status === 1) return false;
  throw new Refusal(`git merge-base could not compare ${commit} with ${mainRef}`);
}

/**
 * The outputs the resolver emits, exactly: the workflow's steps.resolve
 * references are checked against this list (verify-workflows rule 16), and
 * checkSafe refuses to emit any other set.
 */
export const OUTPUT_KEYS = Object.freeze([
  "name",
  "registry",
  "coordinates",
  "path",
  "version",
  "gate",
  "daggerFn",
  "releaseTag",
  "mirrorRepository",
  "mirrorTag",
  "jsr",
]);

export function checkSafe(out) {
  const keys = Object.keys(out);
  if (keys.length !== OUTPUT_KEYS.length || keys.some((k, i) => k !== OUTPUT_KEYS[i]))
    throw new Error(`resolve-publish emits ${keys.join(",")}, not OUTPUT_KEYS`);
  for (const [k, v] of Object.entries(out))
    if (typeof v !== "string" || !SAFE.test(v))
      throw new Refusal(`refusing to emit ${k}: unsafe characters`);
  return out;
}

/**
 * Resolve a tag (release) or a unit name (dry run). Returns the outputs, or
 * throws a Refusal. `exists` and `isOnMain` are injectable for the tests.
 */
export async function resolvePublish({
  root,
  tag,
  unit: unitName,
  version: dryRunVersion,
  commit = "HEAD",
  mainRef,
  exists = httpExists,
  isOnMain = onMain,
}) {
  if ((tag === undefined) === (unitName === undefined))
    throw new Refusal("pass exactly one of --tag or --unit");
  let manifest;
  try {
    manifest = JSON.parse(readFileSync(join(root, MANIFEST), "utf8"));
  } catch (e) {
    throw new InputError(`cannot read ${MANIFEST} (${e.code ?? e.message})`, { cause: e });
  }
  const units = manifest.publish;
  const roster = manifest.sdks;
  if (!Array.isArray(units) || units.length === 0)
    throw new Refusal(`${MANIFEST}: publish[] is missing or empty`);
  if (!Array.isArray(roster)) throw new Refusal(`${MANIFEST}: sdks[] is missing`);

  let name;
  let tagVersion;
  if (tag !== undefined) {
    const m = tagRegex(manifest.tagFormat).exec(tag);
    if (!m) throw new Refusal(`"${tag}" is not shaped as ${manifest.tagFormat}`);
    ({ name, version: tagVersion } = m.groups);
  } else {
    name = unitName;
    // A dispatch input, which reaches the outputs (and the pack job's paths and
    // the mirror tag) like a tag's version does: held to the same semver.
    if (dryRunVersion !== undefined && !new RegExp(`^${SEMVER}$`).test(dryRunVersion))
      throw new Refusal(`--version "${dryRunVersion}" is not semver (X.Y.Z[-pre])`);
    tagVersion = dryRunVersion;
  }

  // The unit is its primary entry; a jsr entry of the same name rides along (#935).
  const unit = units.find((u) => u?.name === name && u?.registry !== JSR);
  if (!unit) throw new Refusal(`no publish unit is named "${name}"`);
  const jsr = units.find((u) => u?.name === name && u?.registry === JSR);
  if (jsr !== undefined) {
    const problems = jsrProblems(manifest, root, (u) => declaredVersion(u, root, tagVersion));
    if (problems.length > 0) throw new Refusal(`${MANIFEST}: ${problems[0]}`);
  }
  if (typeof unit.registry !== "string" || unit.registry === "")
    throw new Refusal(`unit "${name}" names no registry`);
  if (unit.registry === "none")
    throw new Refusal(`unit "${name}" has no registry: ${unit.reason ?? "no reason given"}`);
  if (unit.blockedBy) throw new Refusal(`unit "${name}" is blocked by ${unit.blockedBy}`);

  const gate = gateOf(unit, roster);
  const version = declaredVersion(unit, root, tagVersion);
  if (tagVersion !== undefined && version !== tagVersion)
    throw new Refusal(
      `tag version ${tagVersion} differs from the ${version} that ${unit.name} declares`,
    );

  if (tag !== undefined) {
    if (mainRef === undefined)
      throw new Refusal("a release tag needs --main-ref: release tags are cut from main only");
    // Both are `git merge-base` arguments: one starting with `-` is an option.
    for (const [flag, v] of [
      ["--commit", commit],
      ["--main-ref", mainRef],
    ])
      if (String(v).startsWith("-"))
        throw new Refusal(`${flag} "${String(v)}" starts with -: it would be read as a git option`);
    const problem = sharedFreshnessProblem(root, unit, units, commit, declaredVersion);
    if (problem) throw new Refusal(problem);
    await verifyPrerequisites(unit, units, root, exists);
    if (!isOnMain(root, commit, mainRef))
      throw new Refusal(`${commit} is not on ${mainRef}: release tags are cut from main only`);
  }

  return checkSafe({
    name: unit.name,
    registry: unit.registry,
    coordinates: unit.coordinates,
    path: unit.path,
    version,
    gate: gate.gate,
    daggerFn: gate.daggerFn ?? "",
    releaseTag: unit.releaseTag ? fill(unit.releaseTag, version) : "",
    mirrorRepository: unit.mirror?.repository ?? "",
    mirrorTag: unit.mirror ? fill(unit.mirror.releaseTag, version) : "",
    jsr: jsr?.coordinates ?? "",
  });
}

/** The CLI flags, by name: an explicit table, never a string transform. */
const FLAGS = Object.freeze({
  "--tag": "tag",
  "--unit": "unit",
  "--version": "version",
  "--commit": "commit",
  "--main-ref": "mainRef",
});

export function parseArgs(argv) {
  const out = {};
  for (let i = 0; i < argv.length; i += 2) {
    const key = FLAGS[argv[i]];
    const v = argv[i + 1];
    if (key === undefined || v === undefined || key in out)
      throw new InputError(
        "usage: resolve-publish.mjs (--tag <tag> --main-ref <ref> | --unit <name> [--version <v>]) [--commit <sha>]",
      );
    out[key] = v;
  }
  return out;
}

async function main() {
  const root = resolve(fileURLToPath(import.meta.url), "..", "..", "..");
  let args;
  try {
    args = parseArgs(process.argv.slice(2));
  } catch (e) {
    console.error(e.message);
    return 2;
  }
  try {
    const out = await resolvePublish({ root, ...args });
    if (process.env.GITHUB_OUTPUT)
      appendFileSync(
        process.env.GITHUB_OUTPUT,
        Object.entries(out)
          .map(([k, v]) => `${k}=${String(v)}\n`)
          .join(""),
      );
    console.log(JSON.stringify(out));
    return 0;
  } catch (e) {
    if (e instanceof Refusal) {
      console.error(`refused: ${e.message}`);
      return 1;
    }
    console.error(`resolve-publish: ${e?.message ?? e}`);
    return 2;
  }
}

if (isEntry(process.argv[1], fileURLToPath(import.meta.url))) process.exitCode = await main();
