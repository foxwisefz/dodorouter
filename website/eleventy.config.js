import anchor from "markdown-it-anchor";
import fs from "node:fs";
import path from "node:path";

export default function (eleventyConfig) {
  let decodeText;
  // Keep this short clip seekable even on static hosts without byte ranges.
  eleventyConfig.addWatchTarget("prototype/conversation.mp3");
  eleventyConfig.addGlobalData("conversationAudio", () =>
    fs.readFileSync("prototype/conversation.mp3").toString("base64"));
  // The demo and the research prototype use the same audio, timing and player.
  for (const name of ["media","samples","player","studio"]) {
    eleventyConfig.addPassthroughCopy({[`prototype/${name}.js`]: `assets/storytime/${name}.js`});
  }
  // Copy static assets
  eleventyConfig.addPassthroughCopy("src/assets");

  for (const file of ["dodo.mjs", "external.mjs", "elixir/dodo_events.ex", "elixir/reconnect.exs", "elixir/dodo_replay.ex", "elixir/dodo_voice_replay.ex", "elixir/walkbot_adapter.ex", "elixir/walkbot.exs", "elixir/example.json", "examples/walkbot.mjs", "examples/walkbot-policy.mjs", "examples/story-experiment.mjs"]) {
    eleventyConfig.addPassthroughCopy({["../sdk/" + file]: "sdk/" + file});
  }

  // Watch for CSS changes
  eleventyConfig.addWatchTarget("src/css/");

  // Add a date filter for Nunjucks
  eleventyConfig.addFilter("date", function (value, format) {
    const date = value === "now" ? new Date() : (value instanceof Date ? value : new Date(value));
    return date.getFullYear().toString();
  });

  // Give every docs heading a stable, linkable id (h2/h3 only — h1 is the
  // page title and doesn't need one).
  eleventyConfig.amendLibrary("md", (mdLib) => {
    decodeText = mdLib.utils.unescapeAll;
    mdLib.use(anchor, {
      level: [2, 3],
      slugify: (s) =>
        String(s)
          .trim()
          .toLowerCase()
          .replace(/[^a-z0-9]+/g, "-")
          .replace(/(^-|-$)/g, ""),
      permalink: anchor.permalink.linkInsideHeader({
        placement: "before",
        symbol: "#",
        class: "header-anchor",
        ariaHidden: true,
        renderAttrs: () => ({ tabindex: "-1" }),
      }),
    });
  });

  // Wrap every rendered table in a scroll container so wide reference tables
  // don't blow out the viewport on narrow screens.
  eleventyConfig.amendLibrary("md", (mdLib) => {
    const defaultOpen =
      mdLib.renderer.rules.table_open ||
      ((tokens, idx, options, _env, self) => self.renderToken(tokens, idx, options));
    const defaultClose =
      mdLib.renderer.rules.table_close ||
      ((tokens, idx, options, _env, self) => self.renderToken(tokens, idx, options));

    mdLib.renderer.rules.table_open = (tokens, idx, options, env, self) =>
      '<div class="docs-table-scroll">' + defaultOpen(tokens, idx, options, env, self);
    mdLib.renderer.rules.table_close = (tokens, idx, options, env, self) =>
      defaultClose(tokens, idx, options, env, self) + "</div>";
  });

  // Docs pages: everything under src/docs/, ordered by front-matter `order`.
  // This is the single source of truth the sidebar, prev/next links, and
  // llms-full.txt are all built from.
  eleventyConfig.addCollection("docsPages", (api) =>
    api.getFilteredByGlob("src/docs/**/*.md").sort((a, b) => (a.data.order ?? 0) - (b.data.order ?? 0))
  );

  // The contents rail and search use the actual anchored headings emitted by
  // markdown-it, including its disambiguation of duplicate heading IDs.
  const plainText = (html) => decodeText(html
    .replace(/<a\b[^>]*class="header-anchor"[^>]*>[\s\S]*?<\/a>/g, "")
    .replace(/<\/(?:p|li|tr|td|th|pre|div|h[1-6])>|<br\s*\/?>/gi, " ")
    .replace(/<[^>]+>/g, "")
  ).replace(/\s+/g, " ").trim();

  function headings(html) {
    const matches = [...html.matchAll(/<h([23])\b[^>]*\sid="([^"]+)"[^>]*>([\s\S]*?)<\/h\1>/g)];
    return matches.map((match, i) => ({
      level: Number(match[1]),
      id: match[2],
      text: plainText(match[3]),
      start: match.index,
      body: plainText(html.slice(match.index + match[0].length, matches[i + 1]?.index)),
    }));
  }

  eleventyConfig.addFilter("headings", headings);
  eleventyConfig.addFilter("docsSearchData", (pages) => {
    const entries = pages.flatMap(({ data, url, templateContent }) => {
      const sections = headings(templateContent);
      const intro = plainText(templateContent.slice(0, sections[0]?.start));
      return [
        { url, title: data.title, guide: data.title, text: [data.description, intro].join(" ") },
        ...sections.map((s) => ({
          url: url + "#" + s.id,
          title: s.text,
          guide: data.title,
          text: s.body || data.description,
        })),
      ];
    });
    // Keep code examples containing HTML inert inside the JSON script element.
    return JSON.stringify(entries).replaceAll("<", "\\u003c");
  });

  eleventyConfig.addFilter("findIndexByUrl", (arr, url) =>
    Array.isArray(arr) ? arr.findIndex((item) => item.url === url) : -1
  );

  // "/docs/quickstart/" -> "/docs/quickstart.md" ; "/docs/" -> "/docs.md"
  eleventyConfig.addFilter("mdTwinUrl", (url) => {
    if (!url) return "";
    const trimmed = url.endsWith("/") ? url.slice(0, -1) : url;
    return trimmed + ".md";
  });

  // Raw markdown body (front matter stripped) of a docs page, keyed by its
  // input path — this is what llms-full.txt and each page's .md twin route
  // are built from, so the "view as markdown" version is always the exact
  // source of truth, not a lossy re-derivation from rendered HTML.
  eleventyConfig.addFilter("rawMarkdownBody", (inputPath) => {
    const abs = path.resolve(inputPath);
    const raw = fs.readFileSync(abs, "utf8");
    return raw.replace(/^---\r?\n[\s\S]*?\r?\n---\r?\n/, "").trim();
  });

  return {
    dir: {
      input: "src",
      output: "_site",
      includes: "_includes",
      layouts: "_layouts",
      data: "_data",
    },
    templateFormats: ["html", "njk", "md", "txt"],
    htmlTemplateEngine: "njk",
    markdownTemplateEngine: "njk",
  };
}
