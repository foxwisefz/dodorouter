// Optional release check after npm run build. Uses an existing playwright-core and Chrome.
import assert from 'node:assert/strict'
import {readFile} from 'node:fs/promises'
import {createServer} from 'node:http'
import {extname, resolve, sep} from 'node:path'
import {fileURLToPath} from 'node:url'
import {once} from 'node:events'

const {chromium} = await import(process.env.PLAYWRIGHT_CORE || 'playwright-core')
const root = fileURLToPath(new URL('../_site/', import.meta.url))
const types = {
  '.html': 'text/html; charset=utf-8', '.js': 'text/javascript', '.css': 'text/css',
  '.woff2': 'font/woff2', '.webp': 'image/webp', '.png': 'image/png', '.mp3': 'audio/mpeg'
}
const server = createServer(async (req, res) => {
  try {
    const path = new URL(req.url, 'http://localhost').pathname
    const file = resolve(root, '.' + path + (path.endsWith('/') ? 'index.html' : ''))
    if (!file.startsWith(resolve(root) + sep)) throw new Error('Outside site')
    const bytes = await readFile(file)
    res.writeHead(200, {'Content-Type': types[extname(file)] || 'application/octet-stream'})
    res.end(bytes)
  } catch {
    res.writeHead(404).end()
  }
})
const browser = await chromium.launch({executablePath: process.env.CHROME_PATH})
const failures = []
try {
  server.listen(0, '127.0.0.1')
  await once(server, 'listening')
  const origin = 'http://127.0.0.1:' + server.address().port
  async function open(width, javaScriptEnabled) {
    const page = await browser.newPage({javaScriptEnabled, viewport: {width, height: 850}})
    page.setDefaultTimeout(12000)
    page.on('pageerror', error => failures.push(error.message))
    page.on('response', response => {
      if (!response.ok()) failures.push(response.status() + ' ' + response.url())
    })
    await page.route('**/*', route => {
      const request = route.request()
      if (new URL(request.url()).origin !== origin || request.method() !== 'GET') {
        failures.push(request.method() + ' ' + request.url())
        return route.abort()
      }
      return route.continue()
    })
    await page.emulateMedia({reducedMotion: 'reduce'})
    // Exercise both assignments rather than relying on chance in a release check.
    await page.addInitScript(n => { Math.random = () => n }, width === 375 ? 0.8 : 0.2)
    await page.goto(origin)
    return page
  }

  for (const width of [1366, 375]) {
    const page = await open(width, true)
    const scene = page.locator('#scene')
    const action = name => scene.locator('[data-action="' + name + '"]')
    async function fits() {
      const overflow = await page.evaluate(() => document.documentElement.scrollWidth - innerWidth)
      assert.ok(overflow <= 1, width + 'px viewport overflow by ' + overflow + 'px on ' + await scene.innerText())
    }
    async function reveal(expected) {
      await action('reveal').click()
      assert.match(await scene.innerText(), expected)
    assert.deepEqual(await scene.locator('thead th').allTextContents().then(v=>v.slice(1).map(x=>x[0])),['A','B'])
      for (const value of ['4.8', '1.2', '$0.042', '$0.031']) {
        assert.ok((await scene.innerText()).includes(value), 'Missing result ' + value)
      }
      await fits()
    }

    const capture = async name => {
      if (!process.env.LAUNCH_SCREENSHOTS) return
      await page.evaluate(() => document.fonts.ready)
      await page.screenshot({path: resolve(process.env.LAUNCH_SCREENSHOTS, 'o2-' + name + '-' + width + '.png')})
    }
    await capture('hero')
    await page.click('#try')
    const recording=page.locator('#recording')
    await page.waitForFunction(()=>document.querySelector('#recording').currentTime>0.05)
    assert.equal(await recording.evaluate(a=>a.paused),false)
    await page.click('#toggle')
    assert.equal(await recording.evaluate(a=>a.paused),true)
    await capture('conversation')
    await page.click('[data-at="7"]')
    await page.waitForSelector('[data-at="7"].speaking',{timeout:1500})
    assert.match(await page.innerText('.speaking'),/Are you there/)
    await page.waitForSelector('[data-at="9"].speaking')
    await fits()
    await page.click('#investigate summary')
    await page.click('#test-writer')
    assert.equal(await recording.evaluate(a=>a.paused),true)
    await action('listen').click()
    await capture('listen')
    await scene.locator('summary').first().click()
    assert.match(await scene.innerText(), /lunchbox|brothers/)
    assert.equal(await scene.locator('details[open]').count(),1)
    await scene.locator('summary').first().click()
    await action('play0').waitFor()
    await fits()
    await action('reveal').waitFor()
    await reveal(/no vote|without voting|unrated/i)
    await page.click('#diagnose')
    await page.click('[data-at="9"]')
    await page.waitForFunction(()=>document.querySelector('#recording').ended)
    assert.match(await page.innerText('#investigate'),/first answer/)
    await page.locator('#investigate').scrollIntoViewIfNeeded()
    await capture('trace')
    await fits()
    await page.click('#test-writer')
    await action('listen').click()
    await action('play0').click()
    await page.click('#skip0')
    await page.locator('#skip0').waitFor({state: 'hidden'})
    await action('play1').click()
    await page.locator('#skip1').waitFor()
    assert.equal(await page.textContent('#time0'), 'Ready')
    await page.click('#skip1')
    await action('vote0').click()
    assert.equal(await action('vote0').getAttribute('aria-pressed'), 'true')
    await action('vote1').click()
    assert.equal(await action('vote0').getAttribute('aria-pressed'), 'false')
    assert.equal(await action('vote1').getAttribute('aria-pressed'), 'true')
    await reveal(/chose B|choice.+B|picked B|prefer(?:red)? B/i)
    assert.match(await scene.innerText(),width === 375 ? /B · Current/ : /B · New/)
    assert.match(await scene.innerText(),width === 375 ? /picked the current writer/ : /picked the faster storyteller/)
    await page.click('#again')
    await action('vote0').click()
    await reveal(/chose A/i)
    assert.match(await scene.innerText(),width === 375 ? /picked the faster storyteller/ : /picked the current writer/)
    await capture('result')
    await action('review').click()
    await fits()
    await action('ship').click()
    await action('rollback').click()
    await fits()
    await page.click('#again')
    await action('vote2').click()
    await reveal(/no preference|tie/i)
    await action('review').click()
    await action('keep').click()
    await fits()
    await page.close()
  }
  const plain = await open(375, false)
  const fallback = plain.locator('#studio')
  await fallback.waitFor()
  assert.match(await fallback.innerText(), /JavaScript|transcript|writer|story/i)
  await plain.close()
  assert.deepEqual(failures, [])
  console.log('Passed desktop, mobile and no-script homepage journeys')
} finally {
  await browser.close()
  server.close()
}
