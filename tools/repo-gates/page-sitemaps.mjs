// SPDX-License-Identifier: MIT
import { SaxesParser } from "saxes";

const landing = "https://confeature.io";
const docs = "https://docs.confeature.io";
const namespace = "http://www.sitemaps.org/schemas/sitemap/0.9";
const maxBytes = 2 * 1024 * 1024;

function requireMap(ok, reason) {
  if (!ok) throw new Error(reason);
}

function locations(xml, index) {
  const root = index ? "sitemapindex" : "urlset";
  const entry = index ? "sitemap" : "url";
  const parser = new SaxesParser({ xmlns: true });
  const result = [];
  const path = [];
  let value;
  let found;
  parser.on("doctype", () => {
    throw new Error("DTD refused");
  });
  parser.on("opentag", ({ uri, local }) => {
    const name = uri === namespace ? local : null;
    if (!path.length) requireMap(name === root, "unexpected root");
    if (path.length === 1) {
      requireMap(name === entry, "unexpected entry");
      found = false;
    }
    requireMap(value === undefined, "nested location");
    if (path.length === 2 && name === "loc") {
      requireMap(!found, "duplicate location");
      value = "";
    }
    path.push(name);
  });
  const append = (text) => {
    if (value !== undefined) value += text;
  };
  parser.on("text", append);
  parser.on("cdata", append);
  parser.on("closetag", () => {
    path.pop();
    if (value !== undefined) {
      requireMap(value.trim(), "empty location");
      result.push(value.trim());
      value = undefined;
      found = true;
    }
    if (path.length === 1) requireMap(found, "missing location");
  });
  parser.write(xml).close();
  requireMap(result.length, "empty sitemap");
  return result;
}

async function readMap(url, signal, index = false) {
  try {
    const response = await fetch(url, { signal, redirect: "error", credentials: "omit" });
    if (response.status !== 200 || !response.body) throw new Error("unavailable");
    const decoder = new TextDecoder("utf-8", { fatal: true });
    let bytes = 0;
    let xml = "";
    for await (const chunk of response.body) {
      bytes += chunk.byteLength;
      requireMap(bytes <= maxBytes, "oversized response");
      xml += decoder.decode(chunk, { stream: true });
    }
    return locations(xml + decoder.decode(), index);
  } catch {
    throw new Error("Unavailable or invalid sitemap: " + url);
  }
}

function addPages(pages, origin, locations) {
  for (const loc of locations) {
    requireMap(loc.startsWith(origin + "/"), "unexpected page origin in " + origin);
    const url = new URL(loc);
    requireMap(url.href === loc && !url.search && !url.hash, "unexpected page URL in " + origin);
    pages.add(loc);
  }
}

export async function livePages() {
  const signal = AbortSignal.timeout(30_000);
  const pages = new Set();
  addPages(pages, landing, await readMap(landing + "/sitemap.xml", signal));
  const children = await readMap(docs + "/sitemap-index.xml", signal, true);
  requireMap(children.length <= 16, "too many docs sitemaps");
  for (const child of new Set(children)) {
    requireMap(
      /^https:\/\/docs\.confeature\.io\/sitemap-\d+\.xml$/.test(child),
      "unexpected docs sitemap path",
    );
    addPages(pages, docs, await readMap(child, signal));
  }
  return pages;
}
