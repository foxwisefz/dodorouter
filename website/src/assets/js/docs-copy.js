const pageButton = document.getElementById("docs-copy-page");
const pageStatus = document.getElementById("docs-page-status");
const rawPage = document.getElementById("docs-raw-page");

pageButton.hidden = false;
pageButton.addEventListener("click", async () => {
  if (pageButton.hasAttribute("aria-busy")) return;
  pageButton.setAttribute("aria-busy", "true");
  pageStatus.textContent = "Loading Markdown…";
  try {
    const markdown = fetch(rawPage.href).then(response => {
      if (!response.ok) throw new Error("Markdown unavailable");
      return response.text();
    });

    // Safari requires the clipboard operation to start during the click.
    // A promised ClipboardItem lets the HTTP response finish afterwards.
    if (navigator.clipboard?.write && window.ClipboardItem) {
      const blob = markdown.then(text => new Blob([text], { type: "text/plain" }));
      const item = new ClipboardItem({ "text/plain": blob });
      await Promise.all([blob, navigator.clipboard.write([item])]);
    } else {
      const text = await markdown;
      await navigator.clipboard.writeText(text);
    }
    pageStatus.textContent = "Page copied.";
  } catch (error) {
    pageStatus.textContent = error.message === "Markdown unavailable"
      ? "Couldn’t load the Markdown. Try again."
      : "Copy failed. Open View as Markdown to copy the text manually.";
  } finally {
    pageButton.removeAttribute("aria-busy");
  }
});

for (const code of document.querySelectorAll(".docs-prose pre > code")) {
  const pre = code.parentElement;
  const example = document.createElement("div");
  example.className = "docs-example";
  const toolbar = document.createElement("div");
  toolbar.className = "docs-code-toolbar";
  const language = code.className.match(/\blanguage-([\w-]+)/)?.[1];
  if (language) {
    const label = document.createElement("span");
    label.textContent = { bash: "Shell", json: "JSON", http: "HTTP", toml: "TOML" }[language] || language;
    toolbar.append(label);
  }
  const status = document.createElement("span");
  status.setAttribute("role", "status");
  const copy = document.createElement("button");
  copy.type = "button";
  copy.textContent = "Copy code";
  toolbar.append(status, copy);
  pre.before(example);
  example.append(toolbar, pre);
  pre.tabIndex = 0;

  copy.addEventListener("click", async () => {
    status.textContent = "";
    try {
      await navigator.clipboard.writeText(code.textContent);
      status.textContent = "Code copied.";
    } catch {
      pre.focus({ preventScroll: true });
      const range = document.createRange();
      range.selectNodeContents(code);
      const selection = window.getSelection();
      selection.removeAllRanges();
      selection.addRange(range);
      status.textContent = "Code selected. Use your device’s Copy command.";
    }
  });
}
