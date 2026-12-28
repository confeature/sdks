# @confeature/repo-gates

This repository's own gates (`pnpm run verify` runs them all) and their tests.

- `verify-workflows.mjs` holds the release workflows to the rules its header
  lists (environments, credentials, the strict shell grammar of credentialed
  jobs, pinned env, the frozen action surface, expression references, …).
- `verify-declarations.mjs` checks that every gate is wired where
  `CONTRIBUTING.md`'s table says.
- `verify-page-links.mjs` checks page URLs in tracked Markdown against the live
  landing and documentation sitemaps. Use a trailing slash on documentation
  links. If a sitemap is unavailable, restore access and rerun `pnpm run verify:page-links`.
- `verify-default-hosts.mjs` holds every SDK's default base URL to
  `EXPECTED_DEFAULT` (one `DEFAULT_SITES` row per place a default is written,
  and no default constant outside them), and every `confeature.io` host under
  `apps/sdk-*/` to `KNOWN_HOSTS`, the four test trees excepted. `--resolve`,
  run by `verify.yml` only, checks that those hosts resolve, that a random
  name and every `RETIRED_HOSTS` entry are NXDOMAIN, and that the default's
  `/healthz` answers 200; its tests judge that mode through stubs, offline.
- `lockfile-versions.test.mjs` fails if `pnpm-lock.yaml` resolves more than
  one `@types/node` (or none): two versions make Node's global types depend
  on which one pnpm hoists. It also fails if `undici-types` resolves more
  than once, or if `bun-types` loses the `undici-types` edge that
  `packageExtensions` in `pnpm-workspace.yaml` declares for it: without it,
  sdk-bun's Request and Headers types depend on pnpm's hoist link.
- `run-live-suite.mjs` is the one implementation that runs an SDK's live
  suite: it finds its manifest `liveSuite.runner`, refuses it on any
  `manifestProblems` finding about that SDK or the whole manifest, and runs it
  from the repository root as `bash` under its `runnerArgv`, passing its exit
  code through. Dagger's `live-suite --sdk` runs it in the live
  container and the macOS job runs it natively; nothing else runs a runner.
- `swift-precheck.test.mjs` holds `scripts/swift-precheck.sh`, the one home of
  the Xcode the Swift SDK is judged with: in CI mode (`CI` non-empty or
  `GITHUB_ACTIONS=true`) anything but the pinned Xcode is red, and the pin is
  handed to the job's later steps through `GITHUB_ENV`; locally a missing pin
  is a loud WARN. It runs a sandbox copy against fake Apple tools, so it runs
  on Linux too.
- `contract-importers.mjs` finds every file that imports the generated
  contract (`packages/contract/src/generated/api.ts`): through the CLI's
  import-map alias, by path, by a link or by a copy. Its test fails on one
  outside `apps/cli` and the contract package (#1188): the CLI is the
  contract's one public consumer. It fails closed on an empty or unreadable
  tree.
- The `*.test.mjs` files run under `pnpm vp run -F @confeature/repo-gates test`.

## Row snapshots

The refuses tables of `release-workflows.test.mjs` (mutations of the real
workflows) and the rule-3 table of `verify-workflows.test.mjs` assert each
row's own reason, and also every finding the row produces, sorted, against
`fixtures/row-findings.json` and `fixtures/rule3-findings.json`. A rule
change that adds or removes findings changes these snapshots:

```sh
pnpm --filter @confeature/repo-gates record:row-findings
git diff tools/repo-gates/fixtures/
```

Review the diff before committing it: it shows exactly which findings
appeared or disappeared, row by row. Recording (`RECORD_ROW_FINDINGS=1`) is
refused when `CI` is set, and refused on a filtered run that saw fewer rows
than the snapshot holds; it merges what ran into the stored map. Every table
registers its labels when the suite is collected (`rows()`), so each suite
checks, after its rows ran, that no two rows share a label, that every
registered row has a snapshot and no snapshot is left over, whatever subset
ran.
