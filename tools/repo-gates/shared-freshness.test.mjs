// SPDX-License-Identifier: MIT
import { execFileSync } from "node:child_process";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { afterEach, expect, it, vi } from "vitest";
import { MANIFEST, resolvePublish } from "../sdk-pack/resolve-publish.mjs";

const repo = fileURLToPath(new URL("../../", import.meta.url));
const shared = "@confeature/sdk-shared";
const json = (path) => JSON.parse(readFileSync(join(repo, path), "utf8"));
const manifest = json(MANIFEST);
const units = manifest.publish.filter((u) => u.registry === "npm");
const roots = [];
afterEach(() => {
  for (const dir of roots.splice(0)) rmSync(dir, { recursive: true, force: true });
});

it("enumerates all npm consumers of the shared runtime", () => {
  const names = [];
  for (const unit of units) {
    const pkg = json(join(unit.path, "package.json"));
    if (
      ["dependencies", "optionalDependencies", "peerDependencies"].some((k) =>
        Object.hasOwn(pkg[k] ?? {}, shared),
      )
    ) {
      names.push(unit.name);
      expect(unit.after).toContain("shared");
    }
  }
  expect(names).toEqual(["node"]);
});

function fixture({
  after = ["shared"],
  range = "workspace:^",
  tag = true,
  section = "dependencies",
} = {}) {
  const root = mkdtempSync(join(tmpdir(), "sdk-fresh-"));
  roots.push(root);
  const git = (...args) =>
    execFileSync(
      "git",
      [
        "-c",
        "user.name=Test",
        "-c",
        "user.email=test@example.invalid",
        "-c",
        "commit.gpgsign=false",
        "-c",
        "tag.gpgsign=false",
        ...args,
      ],
      { cwd: root },
    );
  const put = (path, data) => {
    mkdirSync(dirname(join(root, path)), { recursive: true });
    writeFileSync(
      join(root, path),
      typeof data === "string" ? data : JSON.stringify(data, null, 2),
    );
  };
  const commit = () => {
    git("add", ".");
    git("commit", "-qm", "fixture");
  };
  const node = units.find((u) => u.name === "node");
  const library = units.find((u) => u.name === "shared");
  put(MANIFEST, { ...manifest, publish: [{ ...node, after }, library] });
  put("apps/sdk-node/package.json", {
    name: node.coordinates,
    version: "1.0.0",
    [section]: { [shared]: range },
  });
  put("packages/sdk-shared/package.json", { version: "1.0.0", name: shared });
  for (const path of ["src/index.ts", "vite.config.ts", "tsconfig.json"])
    put("packages/sdk-shared/" + path, "original");
  git("init", "-q");
  commit();
  if (tag) git("tag", "sdk-shared-v1.0.0");
  const exists = vi.fn(async () => true);
  const resolve = () => resolvePublish({ root, tag: "sdk-node-v1.0.0", mainRef: "HEAD", exists });
  return { root, git, put, commit, resolve, exists };
}

it.each(["src/index.ts", "vite.config.ts", "tsconfig.json", "package.json"])(
  "rejects stale %s even with registry success",
  async (path) => {
    const f = fixture();
    f.put(
      "packages/sdk-shared/" + path,
      path === "package.json" ? { version: "1.0.0", name: shared, main: "changed" } : "changed",
    );
    f.commit();
    await expect(f.resolve()).rejects.toThrow(/stale.*sdk-shared-v1.0.0/);
    expect(f.exists).not.toHaveBeenCalled();
  },
);
it("requires the release tag and leaves unit dry runs offline", async () => {
  const f = fixture({ tag: false });
  await expect(f.resolve()).rejects.toThrow(/sdk-shared-v1.0.0/);
  await expect(
    resolvePublish({ root: f.root, unit: "node", exists: f.exists }),
  ).resolves.toMatchObject({ name: "node" });
  expect(f.exists).not.toHaveBeenCalled();
});
it.each(["dependencies", "optionalDependencies", "peerDependencies"])(
  "checks %s before iterating after",
  async (section) => {
    await expect(fixture({ after: [], section }).resolve()).rejects.toThrow(/after.*shared/);
  },
);
it("rejects an obsolete minimum", async () => {
  await expect(fixture({ range: "^0.1.0" }).resolve()).rejects.toThrow(/workspace/);
});
it("ignores documentation but still requires the exact registry release", async () => {
  const f = fixture();
  f.put("packages/sdk-shared/README.md", "docs");
  f.commit();
  await expect(f.resolve()).resolves.toMatchObject({ name: "node" });
  f.exists.mockResolvedValueOnce(false);
  await expect(f.resolve()).rejects.toThrow(/not published yet/);
});
it("accepts matching source after a shared release", async () => {
  const f = fixture();
  f.put("packages/sdk-shared/src/index.ts", "new");
  f.put("packages/sdk-shared/package.json", { version: "1.0.1", name: shared });
  f.commit();
  f.git("tag", "-a", "sdk-shared-v1.0.1", "-m", "release");
  await expect(f.resolve()).resolves.toMatchObject({ name: "node" });
  expect(f.exists).toHaveBeenCalledWith(
    "https://registry.npmjs.org/@confeature%2fsdk-shared/1.0.1",
    undefined,
  );
});
it("refuses missing build inputs", async () => {
  const f = fixture();
  f.git("rm", "-q", "packages/sdk-shared/tsconfig.json");
  f.commit();
  await expect(f.resolve()).rejects.toThrow(/build inputs/);
});
it("does not trust an older tag after a version change", async () => {
  const f = fixture();
  f.put("packages/sdk-shared/package.json", { version: "1.0.1", name: shared });
  f.commit();
  await expect(f.resolve()).rejects.toThrow(/sdk-shared-v1.0.1/);
});
it("does not treat bundled development tools as runtime imports", async () => {
  const f = fixture({ section: "devDependencies", tag: false });
  await expect(f.resolve()).resolves.toMatchObject({ name: "node" });
  expect(f.exists).toHaveBeenCalledOnce();
});
