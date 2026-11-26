import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";
import { runInNewContext } from "node:vm";

const site = new URL("../_site/", import.meta.url);
const script = readFileSync(new URL("assets/js/docs-copy.js", site), "utf8");
const markdown = readFileSync(new URL("docs.md", site), "utf8");
const rawPage = new URL("https://dodorouter.test/docs.md");

// Exercise the click handler shipped to browsers, with only its DOM and clipboard APIs supplied.
function mountPage(response, useClipboardItem) {
  let clipboardText = "previous clipboard";
  const attributes = new Set();
  const button = {
    hidden: true,
    addEventListener(event, handler) { assert.equal(event, "click"); this.click = handler; },
    hasAttribute: (name) => attributes.has(name),
    setAttribute: (name) => attributes.add(name),
    removeAttribute: (name) => attributes.delete(name),
  };
  const status = { textContent: "" };
  const elements = { "docs-copy-page": button, "docs-page-status": status, "docs-raw-page": rawPage };
  const document = { getElementById: (id) => elements[id], querySelectorAll: () => [] };
  class ClipboardItem {
    constructor(types) { this.types = types; }
    async getType(type) { return this.types[type]; }
  }
  const clipboard = useClipboardItem
    ? { async write([item]) { clipboardText = await (await item.getType("text/plain")).text(); } }
    : { async writeText(text) { clipboardText = text; } };

  runInNewContext(script, {
    document, Blob, ClipboardItem, window: { ClipboardItem }, navigator: { clipboard },
    fetch(url) {
      assert.equal(url, rawPage.href);
      return Promise.resolve(response);
    },
  });
  assert.equal(button.hidden, false);
  return { button, status, readClipboard: () => clipboardText };
}

for (const useClipboardItem of [true, false]) {
  const api = useClipboardItem ? "ClipboardItem" : "writeText";

  test(`Copy page preserves the clipboard on a failed Markdown GET with ${api}`, async () => {
    const page = mountPage(new Response("missing page", { status: 404 }), useClipboardItem);
    await page.button.click();
    assert.equal(page.readClipboard(), "previous clipboard");
    assert.match(page.status.textContent, /couldn’t load the markdown/i);
    assert.equal(page.button.hasAttribute("aria-busy"), false);
  });

  test(`Copy page copies the complete Markdown with ${api}`, async () => {
    const page = mountPage(new Response(markdown), useClipboardItem);
    await page.button.click();
    assert.equal(page.readClipboard(), markdown);
    assert.equal(page.status.textContent, "Page copied.");
    assert.equal(page.button.hasAttribute("aria-busy"), false);
  });
}
