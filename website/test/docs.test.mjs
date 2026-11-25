import assert from "node:assert/strict";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { dirname, join, relative, sep } from "node:path";
import { fileURLToPath } from "node:url";
import test from "node:test";
import { searchDocs } from "../src/assets/js/docs-search.js";

const website = dirname(dirname(fileURLToPath(import.meta.url)));
const source = join(website, "src", "docs");
const output = join(website, "_site");
const read = (path) => readFileSync(path, "utf8");
const { url: origin } = JSON.parse(read(join(website, "src/_data/site.json")));

function markdownFiles(directory) {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const path = join(directory, entry.name);
    if (entry.isDirectory()) return markdownFiles(path);
    return entry.name.endsWith(".md") ? [path] : [];
  });
}

const pages = markdownFiles(source).map((path) => {
  const parts = relative(source, path).split(sep).join("/");
  const url = "/docs/" + parts.replace(/(?:^|\/)index\.md$/, "").replace(/\.md$/, "");
  const directory = url.endsWith("/") ? url : url + "/";
  return {
    path,
    url: directory,
    markdown: directory.slice(0, -1) + ".md",
    html: read(join(output, directory, "index.html")),
  };
});

test("each guide is discoverable and has its original Markdown", () => {
  const overview = pages.find((page) => page.url === "/docs/").html;
  const sidebar = [...overview.matchAll(/<a\b[^>]+>/g)]
    .map(([tag]) => tag)
    .filter((tag) => /class="[^"]*\bdocs-nav-link\b/.test(tag))
    .map((tag) => tag.match(/\bhref="([^"]+)"/)?.[1]);
  const index = read(join(output, "llms.txt"));
  const full = read(join(output, "llms-full.txt"));
  for (const page of pages) {
    const body = read(page.path).replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n/, "").trim();
    assert.ok(sidebar.includes(page.url), `Sidebar missing ${page.url}`);
    assert.ok(index.includes(`](${origin}${page.url})`), `llms.txt missing ${page.url}`);
    assert.ok(full.includes(body), `llms-full.txt missing content of ${page.url}`);
    assert.equal(read(join(output, page.markdown)).trim(), body, page.markdown);
    assert.ok(page.html.includes(`href="${page.markdown}"`), `Raw Markdown link missing on ${page.url}`);
  }
});

test("links between published guides resolve to a file and the named section", () => {
  const problems = new Set();
  for (const page of pages) {
    for (const [, href] of page.html.matchAll(/<a\b[^>]*?\shref="([^"]+)"/gi)) {
      const link = new URL(href.replaceAll("&amp;", "&"), origin + page.url);
      if (link.origin !== origin || !/^\/docs(?:\/|\.md$)/.test(link.pathname)) continue;
      const path = join(output, link.pathname, link.pathname.endsWith("/") ? "index.html" : "");
      if (!existsSync(path)) {
        problems.add(`${page.url} → ${link.pathname}`);
      } else if (link.hash && !link.pathname.endsWith(".md")) {
        const id = decodeURIComponent(link.hash.slice(1));
        if (!read(path).includes(`id="${id}"`)) problems.add(`${page.url} → ${link.pathname}${link.hash}`);
      }
    }
  }
  assert.deepEqual([...problems], []);
});

test("section links display punctuation once", () => {
  for (const page of pages) {
    const doubleEscaped = /<a\b[^>]*\bhref="#[^"]+"[^>]*>[^<]*&amp;amp;/i;
    assert.equal(doubleEscaped.test(page.html), false, page.url);
  }
});

test("search finds real sections by topic, error code and request header", () => {
  const html = read(join(output, "docs/search/index.html"));
  const [, json] = html.match(/<script id="docs-search-index" type="application\/json">([\s\S]*?)<\/script>/);
  const entries = JSON.parse(json);
  for (const page of pages) assert.ok(entries.some((entry) => entry.url === page.url), page.url);
  for (const { url } of entries) {
    const [path, id] = url.split("#");
    if (id) assert.ok(read(join(output, path, "index.html")).includes(`id="${id}"`), url);
  }
  for (const [query, target] of [
    ["idempotency", "/docs/api/#idempotency"],
    ["401 invalid API key", "/docs/troubleshooting/#401-invalid-api-key"],
    ["X-Dodo-User-Id", "/docs/api/#track-usage-by-application-user"],
    ["Python Anthropic", "/docs/api/sdks/#messages-in-python"],
    ["recordings/start", "/docs/api/recordings/#start-a-capture"],
  ]) {
    assert.ok(searchDocs(entries, query).slice(0, 5).some((entry) => entry.url === target), query);
  }
  assert.deepEqual(searchDocs(entries, "xyznonexistentendpoint"), []);
});
