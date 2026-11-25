const normalize = (value) => value.toLowerCase().replace(/[^\p{L}\p{N}]+/gu, " ").trim();

export function searchDocs(entries, query) {
  const phrase = normalize(query);
  if (!phrase) return [];
  const words = [...new Set(phrase.split(" "))];
  const hits = [];

  for (const entry of entries) {
    const title = normalize(entry.title);
    const guide = normalize(entry.guide);
    const body = normalize(entry.text);
    const combined = title + " " + guide + " " + body;
    if (!words.every((word) => combined.includes(word))) continue;

    let score = title === phrase ? 100 : 0;
    if (title.includes(phrase)) score += 30;
    if (body.includes(phrase)) score += 5;
    for (const word of words) {
      if (title.includes(word)) score += 8;
      if (guide.includes(word)) score += 2;
    }
    hits.push({ entry, score });
  }
  return hits.sort((a, b) => b.score - a.score).map((hit) => hit.entry);
}

function excerpt(text, query) {
  const offset = text.toLowerCase().indexOf(query.toLowerCase());
  const start = offset > 70 ? text.lastIndexOf(" ", offset - 40) + 1 : 0;
  const sample = text.slice(start, start + 160);
  const more = start + sample.length < text.length;
  return (start ? "…" : "") + (more ? sample.replace(/\s+\S*$/, "") + "…" : sample);
}

function startSearch() {
  const form = document.querySelector("#docs-search-form");
  const input = form.elements.q;
  const entries = JSON.parse(document.querySelector("#docs-search-index").textContent);
  const status = document.querySelector("#docs-result-count");
  const results = document.querySelector("#docs-results");
  const template = document.querySelector("#docs-result");
  const directory = document.querySelector("#docs-directory");

  function render() {
    const query = input.value.trim();
    const matches = searchDocs(entries, query);
    results.replaceChildren(...matches.map((entry) => {
      const row = template.content.cloneNode(true);
      row.querySelector("a").href = entry.url;
      row.querySelector("[data-title]").textContent = entry.title;
      row.querySelector("[data-guide]").textContent = entry.guide === entry.title ? "" : entry.guide;
      row.querySelector("[data-excerpt]").textContent = excerpt(entry.text, query);
      return row;
    }));
    results.hidden = matches.length === 0;
    directory.hidden = matches.length > 0;
    status.textContent = query
      ? (matches.length ? `${matches.length} result${matches.length === 1 ? "" : "s"}` : "No results. Try a shorter search or browse the guides below.")
      : "";
  }

  function update() {
    const url = new URL(location.href);
    const query = input.value.trim();
    if (query) url.searchParams.set("q", query);
    else url.searchParams.delete("q");
    history.replaceState(null, "", url);
    render();
  }

  input.value = new URL(location.href).searchParams.get("q") || "";
  input.addEventListener("input", update);
  form.addEventListener("submit", (event) => { event.preventDefault(); update(); });
  form.hidden = false;
  render();
}

if (typeof document !== "undefined") startSearch();
