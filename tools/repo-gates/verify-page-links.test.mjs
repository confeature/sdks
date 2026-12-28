// SPDX-License-Identifier: MIT
import { mkdtempSync, mkdirSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { afterEach, expect, it, vi } from "vitest";
import { livePages } from "./page-sitemaps.mjs";
import { pageFindings, readMarkdown } from "./verify-page-links.mjs";

const landing = "https://confeature.io/";
const docs = "https://docs.confeature.io/";
const go = docs + "sdks/go/";
const first = docs + "sitemap-0.xml";
const pages = new Set([landing, go]);
function xml(urls, index = false) {
  const root = index ? "sitemapindex" : "urlset";
  const name = index ? "sitemap" : "url";
  return (
    "<" +
    root +
    ' xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">' +
    urls.map((url) => "<" + name + "><loc>" + url + "</loc></" + name + ">").join("") +
    "</" +
    root +
    ">"
  );
}
function stub(children = [first], body = xml([go])) {
  const fetch = vi.fn(async (url) => {
    if (url === landing + "sitemap.xml") return new Response(xml([landing]));
    if (url === docs + "sitemap-index.xml") return new Response(xml(children, true));
    if (url === first) return new Response(body);
    throw new Error("unexpected request");
  });
  vi.stubGlobal("fetch", fetch);
  return fetch;
}
afterEach(() => {
  vi.unstubAllGlobals();
  vi.restoreAllMocks();
});

it("accepts listed pages with punctuation, fragments and queries in literal examples", () => {
  expect(
    pageFindings(
      [
        "[Go](" + go + ")",
        "[ref]: " + go + "#usage",
        "<" + go + ">",
        "Read " + go + ".",
        '<a href="' + go + '?a=b">Go</a>',
        "`" + go + "`",
        landing.slice(0, -1),
      ].join("\n"),
      pages,
    ),
  ).toEqual([]);
});
it("preserves punctuation in explicit destinations but trims sentence punctuation", () => {
  for (const example of ["[Go](" + go + "!)", "[go]: " + go + "!", '<a href="' + go + '!">Go</a>'])
    expect(pageFindings(example, pages)).toHaveLength(1);
  expect(pageFindings("Visit " + go + "!", pages)).toEqual([]);
});
it("rejects the former README destination without disclosing query values", () => {
  const before = "[Docs](" + go + ")";
  const after = before.replace(go, landing + "docs/sdks/go?key=dummy");
  expect(pageFindings(before, pages)).toEqual([]);
  expect(pageFindings("Go\n" + after, pages)).toEqual([
    { line: 2, reason: "page missing from sitemap" },
  ]);
});
it("leaves unrelated domains alone and only exempts explicit endpoint hosts", () => {
  for (const host of ["cdn", "maven", "cli", "api", "mcp"])
    expect(pageFindings("https://" + host + ".confeature.io/api", pages)).toEqual([]);
  expect(pageFindings("https://example.org/", pages)).toEqual([]);
  for (const bad of [
    go.slice(0, -1),
    go.replace("https", "http"),
    "https://other.confeature.io/",
    "https://foo.api.confeature.io/",
    "https://confeature.io:444/",
    "https://a@confeature.io/",
  ])
    expect(pageFindings(bad, pages)).toHaveLength(1);
});
it("rejects linked files and linked parent directories", () => {
  const dir = mkdtempSync(join(tmpdir(), "links-"));
  try {
    mkdirSync(join(dir, "src"));
    writeFileSync(join(dir, "src/a.md"), go);
    symlinkSync("src", join(dir, "other"));
    symlinkSync("src/a.md", join(dir, "link.md"));
    expect(readMarkdown(dir, "src/a.md")).toBe(go);
    for (const file of ["link.md", "other/a.md"]) expect(() => readMarkdown(dir, file)).toThrow();
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});
it("loads each map once with one deadline and no credentials or redirects", async () => {
  const timeout = vi.spyOn(AbortSignal, "timeout");
  const fetch = stub([first, first]);
  const live = await livePages();
  expect(live).toEqual(pages);
  expect(pageFindings(go + " " + go, live)).toEqual([]);
  expect(timeout).toHaveBeenCalledWith(30000);
  expect(fetch.mock.calls.map(([url]) => url)).toEqual([
    landing + "sitemap.xml",
    docs + "sitemap-index.xml",
    first,
  ]);
  for (const [, opts] of fetch.mock.calls)
    expect(opts).toEqual({
      redirect: "error",
      credentials: "omit",
      signal: fetch.mock.calls[0][1].signal,
    });
});
it.each(
  [
    [],
    Array(17).fill(first),
    ["https://example.org/sitemap-1.xml"],
    [first + "?query"],
    [docs + "other.xml"],
  ].map((children) => [children]),
)("rejects invalid indexes before child requests", async (children) => {
  const fetch = stub(children);
  await expect(livePages()).rejects.toThrow();
  expect(fetch).toHaveBeenCalledTimes(2);
});
it.each([
  "",
  "<urlset>",
  xml([]),
  xml([""]),
  xml([landing]),
  "<!DOCTYPE urlset>" + xml([go]),
  xml([go]) + " ".repeat(2 * 1024 * 1024),
])("rejects invalid child sitemap %#", async (body) => {
  stub([first], body);
  await expect(livePages()).rejects.toThrow();
});
it("includes CDATA text when reading a location", async () => {
  stub([first], xml([docs + "<![CDATA[sdks/go/]]>"]));
  expect(await livePages()).toEqual(pages);
});

it("fails on timeout or HTTP errors", async () => {
  const fetch = stub();
  fetch.mockRejectedValueOnce(new DOMException("private detail", "TimeoutError"));
  await expect(livePages()).rejects.toThrow(/sitemap.xml: timeout$/);
  for (const status of [302, 404, 503]) {
    fetch.mockResolvedValueOnce(new Response(xml([landing]), { status }));
    await expect(livePages()).rejects.toThrow("sitemap.xml: HTTP " + status);
  }
});
