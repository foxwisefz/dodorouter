import assert from "node:assert/strict";
import { readFileSync, statSync } from "node:fs";
import test from "node:test";

const output = new URL("../_site/", import.meta.url);
const origin = "https://www.dodorouter.com";
const registration = "https://api.dodorouter.com/users/register";
const login = "https://api.dodorouter.com/users/log-in";
const sections = ["how-it-works", "features", "providers", "analytics", "pricing"];

function renderedPage(path) {
  return readFileSync(new URL(`.${path}index.html`, output), "utf8");
}

function links(html, path) {
  return [...html.matchAll(/<a\b[^>]*?\shref="([^"]+)"/gi)]
    .map(([, href]) => new URL(href, origin + path));
}

for (const path of ["/", "/v2/"]) {
  const html = renderedPage(path);
  const text = html.replace(/<script\b[^>]*>[\s\S]*?<\/script>/gi, " ")
    .replace(/<[^>]+>/g, " ").replace(/\s+/g, " ");

  test(`${path} has no free-beta hosting claim`, () => {
    assert.equal(text.match(/free while in beta/i)?.[0], undefined);
  });

  test(`${path} accurately describes DodoRouter's license`, () => {
    const badge = html.match(/>\s*(open[- ]source|MIT licensed)\s*(?:<|·|&middot;)/i);
    const claim = text.match(/\bDodoRouter is (?:an? |also )?(?:open[- ]source|MIT licensed)\b/i);
    const release = text.match(/\bself-host (?:our|the) open[- ]source release\b/i);
    assert.equal((badge || claim || release)?.[0], undefined);
  });

  test(`links published on ${path} resolve to built pages and sections`, () => {
    for (const link of links(html, path)) {
      if (link.origin !== origin) continue;
      const file = new URL("." + link.pathname, output);
      const isDirectory = statSync(file).isDirectory();
      if (!isDirectory && !link.hash) continue;
      const target = isDirectory ? renderedPage(link.pathname.replace(/\/?$/, "/")) : readFileSync(file, "utf8");
      if (link.hash) assert.ok(target.includes(`id="${decodeURIComponent(link.hash.slice(1))}"`), link.href);
    }
  });
}

const landing = renderedPage("/");

test("/v2/ serves a usable landing page or points readers to the new one", () => {
  const legacy = renderedPage("/v2/");
  const urls = links(legacy, "/v2/").map(url => url.href);
  const hasLanding = /<h1\b/i.test(legacy) && urls.includes(registration);
  const homeRedirect = /<meta\b[^>]*http-equiv="refresh"[^>]*content="0;\s*url=\/"[^>]*>/i.test(legacy);
  assert.ok(hasLanding || (homeRedirect && urls.includes(origin + "/")));
});

test("hero and social images are published and shared URLs identify the correct page", () => {
  const hero = landing.match(/<section\b[^>]*class="market-hero"[^>]*>([\s\S]*?)<\/section>/i)?.[1];
  const image = hero?.match(/<img\b[^>]*>/i)?.[0];
  assert.ok(image);
  const src = image.match(/\bsrc="([^"]+)"/)?.[1];
  const srcset = image.match(/\bsrcset="([^"]+)"/)?.[1];
  assert.ok(src && srcset, "Expected responsive hero image sources");
  const images = new Set([src, ...srcset.split(",").map(entry => entry.trim().split(/\s+/)[0])]);
  for (const [path, canonical] of [["/", "/"], ["/v2/", "/"], ["/docs/quickstart/", "/docs/quickstart/"]]) {
    const html = renderedPage(path);
    assert.equal(html.match(/<link rel="canonical" href="([^"]+)"/)?.[1], origin + canonical, path);
    assert.equal(html.match(/<meta property="og:url" content="([^"]+)"/)?.[1], origin + canonical, path);
    const social = html.match(/<meta property="og:image" content="([^"]+)"/)?.[1];
    assert.ok(social, `Missing social image on ${path}`);
    images.add(social);
  }
  for (const image of images) {
    const url = new URL(image, origin);
    assert.equal(url.origin, origin);
    const asset = statSync(new URL("." + url.pathname, output));
    assert.ok(asset.isFile() && asset.size > 0, url.pathname);
  }
});

test("the landing page states the monthly hosted price and names the self-hosting license", () => {
  const text = landing.match(/<section\b[^>]*\bid="pricing"[^>]*>([\s\S]*?)<\/main>/i)?.[1]
    ?.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ");
  assert.ok(text);
  assert.match(text, /\$99\s*USD per developer per month\b/i);
  assert.match(text, /O['’]Saasy/i);
});

test("the hero links directly to signup and the replay example", () => {
  const hero = landing.match(/<main\b[^>]*>([\s\S]*?)<\/section>/i)?.[1];
  assert.ok(hero, "Expected a hero in the main landmark");
  const urls = links(hero, "/").map(url => url.href);
  assert.ok(urls.includes(registration), "Hero signup link");
  assert.ok(urls.includes(origin + "/#features"), "Hero replay link");
});

test("both trace scenarios have native controls, labels and rendered outcomes", () => {
  const radios = [...landing.matchAll(/<input\b[^>]*\btype="radio"[^>]*>/gi)]
    .map(([tag]) => tag).filter(tag => tag.includes('name="mt-scenario"'));
  assert.equal(radios.length, 2);
  assert.equal(radios.filter(tag => /\schecked\b/i.test(tag)).length, 1);
  for (const radio of radios) {
    const id = radio.match(/\bid="([^"]+)"/)?.[1];
    const panel = radio.match(/\baria-controls="([^"]+)"/)?.[1];
    assert.ok(id && panel);
    assert.ok(landing.includes(`for="${id}"`), `Missing scenario label for ${id}`);
    assert.ok(landing.includes(`id="${panel}"`), `Missing scenario content for ${id}`);
  }
});

test("the landing sections and header destinations are present without JavaScript", () => {
  for (const section of sections) assert.ok(landing.includes(`id="${section}"`), section);
  const header = landing.match(/<header\b[^>]*>([\s\S]*?)<\/header>/i)?.[1];
  assert.ok(header);
  const urls = links(header, "/").map(url => url.href.replace(/\/$/, ""));
  for (const href of [origin + "/docs", origin + "/#pricing", registration, login]) {
    assert.ok(urls.includes(href), `Missing header link to ${href}`);
  }
});

test("the compact navigation opens natively and includes the desktop destinations", () => {
  const header = landing.match(/<header\b[^>]*>([\s\S]*?)<\/header>/i)?.[1];
  const menu = header?.match(/<details\b[^>]*>([\s\S]*?)<\/details>/i)?.[1];
  assert.ok(menu && /<summary\b/i.test(menu), "Expected a native menu disclosure in the header");
  const urls = links(menu, "/").map(url => url.href.replace(/\/$/, ""));
  for (const href of ["/#features", "/#providers", "/#pricing", "/docs"]) {
    assert.ok(urls.includes(origin + href), `Missing mobile destination ${href}`);
  }
  assert.ok(urls.includes(login), "Mobile login link");
});

test("home connects routing, session cost and model quality", () => {
  const text = landing.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ");
  assert.match(text, /Your traffic is your benchmark/);
  assert.match(text, /Example session · Coding agent/);
  assert.match(text, /The 4¢ fix/);
  assert.ok(landing.includes('/docs/dashboard/#sessions-recordings'));
});

test("the example bill reconciles with the trace and the replay baseline", () => {
  const readings = [...landing.matchAll(/class="reading">([^<]+) · \$(\d+)\.(\d\d)</g)];
  const cents = readings.map(([, , dollars, fraction]) => Number(dollars) * 100 + Number(fraction));
  assert.equal(cents.length, 12);
  assert.equal(cents.reduce((sum, value) => sum + value, 0), 142);
  assert.equal(Math.round(cents[7] / 142 * 100), 37);
  assert.equal(cents[9], 13);
  assert.match(landing, /Call 8 of 12/);
  assert.match(landing, /Current model\s*<strong>13¢/);
});

test("a replay precedes setup and keeps the three integration roles distinct", () => {
  assert.doesNotMatch(landing, /Works with/i);
  assert.ok(landing.indexOf('id="features"') < landing.indexOf('id="analytics"'));
  for (const id of ["baseline", "shortcut", "fix"]) {
    assert.ok(landing.includes('aria-controls="' + id + '-answer"'));
    assert.ok(landing.includes('id="' + id + '-answer"'));
  }
  assert.ok(landing.includes("assert_equal 0"));
  assert.ok(landing.includes("54% less"));
  for (const href of ["api/sdks", "integrations/claude-code", "integrations/codex-cli", "agent-access"]) {
    assert.ok(landing.includes('href="/docs/' + href + '/"'));
  }
});

test("each demo control has a unique label target on the page", () => {
  const ids = [...landing.matchAll(/\sid="([^"]+)"/g)].map(match => match[1]);
  for (const [, target] of landing.matchAll(/<label for="([^"]+)"/g)) {
    assert.equal(ids.filter(id => id === target).length, 1, target);
    assert.ok([...landing.matchAll(/<input\b[^>]*\sid="([^"]+)"/g)].some(([, id]) => id === target));
  }
});

test("the launch leads with a customer conversation and a qualified production decision", () => {
  for (const path of ["/", "/v2/"]) {
    const page = renderedPage(path);
    const text = page.replace(/<[^>]+>/g, " ").replace(/\s+/g, " ");
    const intro = page.split('id="summit-title">')[1].split('id="try"')[0]
      .replace(/<[^>]+>/g, " ").replace(/\s+/g, " ");
    assert.match(intro, /^See how customers experience your AI app\./);
    assert.match(intro, /Storytime.*fictional.*bedtime.*nine seconds/i);
    assert.match(text,/Play the 15-second demo/);
    assert.match(text,/How the nine seconds break down/);
    assert.deepEqual([...page.matchAll(/data-at="(\d+)"/g)].map(m=>Number(m[1])),[0,3,7,9]);
    const audio = page.match(/src="data:audio\/mpeg;base64,([^"]+)"/)?.[1];
    assert.ok(audio && Buffer.from(audio,"base64").equals(readFileSync(new URL("../prototype/conversation.mp3",import.meta.url))));
    assert.match(text,/Fictional example · Prepared audio · Simulated timing and prices/);
    assert.match(text,/Where to focus/);
    assert.match(text,/Change history/);
    assert.match(text,/list_opportunities/);
    assert.match(page,/id="studio"/);
    assert.match(page,/id="try"/);
    assert.match(page,/id="diagnose"/);
    assert.doesNotMatch(page, /autoplay|guaranteed savings|background alerts/i);
    for (const asset of ["media","samples","player","studio"]) {
      assert.ok(page.includes('defer src="/assets/storytime/'+asset+'.js"'));
      assert.ok(statSync(new URL('assets/storytime/'+asset+'.js',output)).size>100);
    }
    for (const target of ["quickstart","routing-changes","agent-access","pipeline-experiments"]) {
      assert.ok(page.includes('href="/docs/'+target+'/"'));
    }
  }
});
