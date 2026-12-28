// SPDX-License-Identifier: MIT

import { RELEASE_PACK_GATES } from "./release-pack-gates.mjs";

/**
 * The declaration itself. `script` is the executable the gate ultimately runs —
 * it is what the orphan sweep matches against, so a gate whose script moves must
 * be updated here or the move is reported as a new orphan.
 *
 * A home is where the gate is INVOKED, never where it is defined. For a
 * `package.json` home the `script` field names the npm script whose body must
 * invoke the gate; checking the file as a whole would let a gate's own one-line
 * definition satisfy its own home. For a workflow home, `before` names the step
 * the gate must precede — without it, a gate can be moved below the deploy it
 * was placed to block and still be "present".
 *
 * A `perJob` home may name `exceptJobs: { <job>: <why> }`: jobs that reach
 * `before` yet do not run the gate, each with its reason, by name (#903). An
 * entry naming no job that reaches `before`, or with no reason, is itself a
 * violation, so an exception cannot outlive its job or hide its why.
 */
/**
 * The public gates. `verify` (the fast gate, no containers) and `ready` (the
 * whole local gate: `verify`, then every containerised SDK suite and the
 * native Swift one) are the two root pipelines; `sdk-publish.yml` is the
 * release tier, where a gate runs before the step that cannot be undone.
 */
export const DECLARED_GATES = {
  "check-bundle-size": {
    // One copy per publishable bundle: each SDK asserts its own gzip budget in
    // its own `postbuild`, so a regression fails the build that produced it.
    // A DIRECT home: the script body runs the executable itself. The homes are
    // reached by `sdk-publish.yml`, which builds the package before it
    // publishes it.
    script: [
      "apps/sdk-browser-js/scripts/check-bundle-size.mjs",
      "apps/sdk-bun/scripts/check-bundle-size.mjs",
      "apps/sdk-cloudflare-worker/scripts/check-bundle-size.mjs",
      "apps/sdk-deno/scripts/check-bundle-size.mjs",
      "apps/sdk-react/scripts/check-bundle-size.mjs",
    ],
    homes: [
      { file: "apps/sdk-browser-js/package.json", script: "postbuild", direct: true },
      { file: "apps/sdk-bun/package.json", script: "postbuild", direct: true },
      { file: "apps/sdk-cloudflare-worker/package.json", script: "postbuild", direct: true },
      { file: "apps/sdk-deno/package.json", script: "postbuild", direct: true },
      { file: "apps/sdk-react/package.json", script: "postbuild", direct: true },
    ],
  },
  ...RELEASE_PACK_GATES,
  "dagger-precheck": {
    // The precondition in front of every containerised suite: it fails fast
    // when the Dagger CLI is missing or the Docker daemon is unreachable, so a
    // run reports a real cause instead of a container error.
    script: "scripts/dagger-precheck.sh",
    homes: [{ file: "package.json", script: "dagger:all", direct: true }],
  },
  "dagger:all": {
    // Every covered SDK's containerised suite (`prepushAll`). Its executable
    // is the wrapper that hands Dagger git's view of the working tree and owns
    // the ceiling: a run past it exits 124, never green.
    script: "tools/dagger-call/dagger-call.sh",
    homes: [{ file: "package.json", script: "ready" }],
  },
  "swift-precheck": {
    // Swift cannot run in the Dagger Linux module, so the Swift SDK is gated
    // natively on macOS.
    script: "scripts/swift-precheck.sh",
    homes: [{ file: "package.json", script: "swift:check", direct: true }],
  },
  "kotlin-apple-fixture": {
    script: "apps/sdk-kotlin-mp/openfeature/integration/check-apple.sh",
    homes: [
      {
        file: ".github/workflows/sdk-gates.yml",
        before: "Link the iOS Maven consumer",
        direct: true,
      },
    ],
  },
  "kotlin-maven-consumer": {
    script: "apps/sdk-kotlin-mp/openfeature/integration/check-maven-consumer.sh",
    homes: [
      {
        file: ".github/workflows/sdk-gates.yml",
        before: "Record the Kotlin Apple checks",
        direct: true,
      },
    ],
  },
  "verify:fmt-lint": {
    script: "tools/repo-gates/verify-fmt-lint.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:json-keys": {
    script: "tools/repo-gates/verify-no-dup-json-keys.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:gate-declarations": {
    script: "tools/repo-gates/verify-declarations.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:workflows": {
    // The release-pipeline rules over every workflow: declared environments,
    // no credential outside one, no install or cache in a credentialed job,
    // no untrusted trigger, no expression in a shell, pinned actions and
    // tools, and tag patterns that agree across trigger, ruleset and policy
    // (#794). Its data is tools/repo-gates/release-settings.json. Three homes:
    // `verify` (which verify.yml runs on every push to main and every pull
    // request, verify-workflows.mjs rule 13), and the first job of each release
    // workflow, over the TAGGED commit's workflows, before the first job that
    // can reach a credential: sdk-publish.yml's resolver and cli-release.yml's
    // release job both need it (#794 review).
    script: "tools/repo-gates/verify-workflows.mjs",
    homes: [
      { file: "package.json", script: "verify" },
      {
        file: ".github/workflows/sdk-publish.yml",
        before: "Resolve the publish unit (tools/sdk-pack/resolve-publish.mjs)",
      },
      {
        file: ".github/workflows/cli-release.yml",
        before: "Refuse a tag that is not on main",
      },
    ],
  },
  "check-on-main": {
    // A `cli-v*` tag on a commit that is not on main publishes nothing
    // (round 10). DIRECT workflow homes: the credentialed jobs run no pnpm, so
    // each runs the script itself, in every job before the step it guards —
    // build before its compile, release and upload before they receive the
    // build. verify-workflows.mjs freezes those steps (FROZEN_JOBS).
    script: "apps/cli/scripts/check-on-main.sh",
    homes: [
      {
        file: ".github/workflows/cli-release.yml",
        before: "Compile all targets",
        perJob: true,
        direct: true,
      },
      {
        file: ".github/workflows/cli-release.yml",
        before: "Receive the build",
        perJob: true,
        direct: true,
        // The guard needs a checkout and runs repository code; the attest job
        // must hold its OIDC token beside neither (#903). It needs build, whose
        // guard ran, and verify-workflows.mjs holds it to its exact shape.
        exceptJobs: {
          attest:
            "ID_TOKEN_EXCEPTIONS (#903): no checkout, no project code beside the OIDC token; it needs build, whose guard ran",
        },
      },
    ],
  },
  "verify:codeowners": {
    // CODEOWNERS names org teams only, never a person (verify-codeowners.mjs).
    script: "tools/repo-gates/verify-codeowners.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:page-links": {
    script: "tools/repo-gates/verify-page-links.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:default-hosts": {
    // Every SDK's default base URL is the CDN's host, byte for byte, and every
    // *.confeature.io host an SDK ships is a known one (offline, in `verify`).
    // Its resolve mode asks DNS and the CDN's /healthz, so it runs only on a
    // runner: verify.yml runs `pnpm run verify:default-hosts:resolve`, which
    // verify-workflows.mjs rule 13 holds there (PUBLIC_GATE_STEPS). The second
    // home is that script, DIRECT, so dropping its `--resolve` is caught by
    // verify-default-hosts.test.mjs's pin and the script itself by this one.
    script: "tools/repo-gates/verify-default-hosts.mjs",
    homes: [
      { file: "package.json", script: "verify" },
      { file: "package.json", script: "verify:default-hosts:resolve", direct: true },
    ],
  },
  "verify:manifest-author": {
    // Every manifest names MakerLabs as its author, with no address. Two
    // homes, the second being the one that matters: a publish cannot be
    // undone — a registry keeps what it is given. Every pack job of
    // sdk-publish.yml (one per registry) runs it before it packs what its
    // publish job uploads, so it is declared per job (#794).
    script: "tools/manifest-author.mjs",
    homes: [
      { file: "package.json", script: "verify" },
      {
        file: ".github/workflows/sdk-publish.yml",
        before: "Pack the release artifact",
        perJob: true,
      },
    ],
  },
  "verify:sdk-extraction": {
    // The engine extracted into packages/sdk-shared stays extracted: what moved
    // into it, what moved into the fixtures package, and what stays in
    // sdk-node still match the filesystem.
    script: "tools/verify-sdk-extraction-manifest.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:seed-schema": {
    // The live-contract harness's seed JSON Schema is GENERATED from
    // `src/seed-schema.ts`, and it is the published description of the seed
    // format. The check runs build, emit and format — every step that produces
    // the committed file — before it compares bytes, so a stale dist cannot
    // pass it.
    script: "tools/test-harness-live-contract/tools/check-seed-schema-drift.mjs",
    homes: [{ file: "package.json", script: "verify" }],
  },
  "verify:wire-cases": {
    // The wire-case corpus is replayed by every SDK, and its schema carries the
    // invariants no single consumer re-derives — `hasConfig` tied to
    // `outcome`, the required `expected` fields.
    script: "packages/test-fixtures-sdk-parity/scripts/validate-wire-cases.ts",
    homes: [{ file: "package.json", script: "verify" }],
  },
};
