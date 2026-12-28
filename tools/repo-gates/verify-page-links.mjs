// SPDX-License-Identifier: MIT
import { execFileSync } from "node:child_process";
import { constants, closeSync, fstatSync, openSync, readSync, realpathSync } from "node:fs";
import { resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { isEntry } from "../lib/is-entry.mjs";
import { livePages } from "./page-sitemaps.mjs";

const root = fileURLToPath(new URL("../../", import.meta.url));
const services = new Set([
  "cdn.confeature.io",
  "maven.confeature.io",
  "cli.confeature.io",
  "api.confeature.io",
  "mcp.confeature.io",
]);
const maxBytes = 2 * 1024 * 1024;

class ReadFailure extends Error {}

export function readMarkdown(directory, file) {
  const path = resolve(directory, file);
  if (!path.startsWith(resolve(directory) + "/") || realpathSync(path) !== path) {
    throw new ReadFailure("unsafe Markdown path");
  }
  const fd = openSync(path, constants.O_RDONLY | constants.O_NOFOLLOW | constants.O_NONBLOCK);
  try {
    const info = fstatSync(fd);
    if (!info.isFile() || info.size > maxBytes) throw new ReadFailure("invalid Markdown file");
    const buffer = Buffer.alloc(info.size);
    if (readSync(fd, buffer) !== info.size || fstatSync(fd).size !== info.size) {
      throw new ReadFailure("incomplete Markdown read");
    }
    return new TextDecoder("utf-8", { fatal: true }).decode(buffer);
  } finally {
    closeSync(fd);
  }
}

function problem(raw, pages) {
  let url;
  try {
    url = new URL(raw);
  } catch {
    return /confeature\.io/i.test(raw) ? "invalid URL" : null;
  }
  const host = url.hostname;
  if (host !== "confeature.io" && !host.endsWith(".confeature.io")) return null;
  if (url.username || url.password || url.port) return "unexpected credentials or port";
  if (services.has(host)) return null;
  if (host !== "confeature.io" && host !== "docs.confeature.io") return "unknown service host";
  if (url.protocol !== "https:") return "page requires HTTPS";
  if (host === "docs.confeature.io" && !url.pathname.endsWith("/"))
    return "docs URL requires trailing slash";
  return pages.has(url.origin + url.pathname) ? null : "page missing from sitemap";
}

// Include literal examples and reference definitions, even outside Markdown link syntax.
export function pageFindings(text, pages) {
  const findings = [];
  for (const [i, line] of text.split(/\r?\n/).entries()) {
    for (const match of line.matchAll(/https?:\/\/[^\s<>"'\x60\])]+/gi)) {
      const raw = match[0];
      let start = match.index;
      while (start > 0 && /\s/.test(line[start - 1])) start--;
      const before = line.slice(Math.max(0, start - 2), start);
      const explicit = /(?:\]\(|\]:|[<"'=])\s*$/.test(before);
      let end = raw.length;
      while (!explicit && end && ".,;:!?*".includes(raw[end - 1])) end--;
      const reason = problem(raw.slice(0, end), pages);
      if (reason) findings.push({ line: i + 1, reason });
    }
  }
  return findings;
}

async function main() {
  const files = execFileSync("git", ["ls-files", "-z", "--", "*"], {
    cwd: root,
    encoding: "utf8",
    maxBuffer: 8 * 1024 * 1024,
  })
    .split("\0")
    .filter((file) => /\.(md|markdown)$/i.test(file));
  if (!files.length) throw new Error("No tracked Markdown files");
  const pages = await livePages();
  for (const file of files) {
    const label = JSON.stringify(file);
    let text;
    try {
      text = readMarkdown(root, file);
    } catch (cause) {
      const reason = cause instanceof ReadFailure ? cause.message : cause.code || "read failure";
      throw new Error("Cannot read tracked Markdown " + label + ": " + reason, { cause });
    }
    for (const { line, reason } of pageFindings(text, pages)) {
      console.error(label + ":" + line + ": " + reason);
      process.exitCode = 1;
    }
  }
  console.log("Checked %d Markdown files against %d live pages", files.length, pages.size);
}

if (isEntry(process.argv[1], fileURLToPath(import.meta.url))) {
  main().catch((error) => {
    console.error("verify-page-links: " + error.message);
    process.exitCode = 1;
  });
}
