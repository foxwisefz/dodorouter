import {test} from "node:test"
import assert from "node:assert/strict"
import {simulate, ReplayLab} from "../replay_lab.js"

test("the comparison runs the Walkbot scenario at both timings without fetch", async t => {
  t.mock.method(globalThis, "fetch", () => assert.fail("the lab runs offline"))
  const baseline = await simulate(2800, 500)
  assert.deepEqual(baseline.map(result => result.ms), [7300, 3300])
  assert.match(baseline[0].note, /cancelled/i)
  assert.match(baseline[1].note, /continued/i)

  const fast = await simulate(1000, 500)
  assert.deepEqual(fast.map(result => result.ms), [1500, 1500])
  assert.match(fast[1].note, /stopped/i)
  assert.deepEqual((await simulate(2500, 500)).map(result => result.ms), [7000, 3000])
  assert.deepEqual((await simulate(6000, 2000)).map(result => result.ms), [12000, 8000])
})

test("changing and resetting timing updates both bars and the conclusion", async () => {
  const targets = new Map()
  const find = selector => {
    if (!targets.has(selector)) targets.set(selector, {style: {}, addEventListener(){}, removeEventListener(){}})
    return targets.get(selector)
  }
  const hook = {...ReplayLab, el: {querySelector: find, addEventListener(){}, removeEventListener(){}}}
  const writer = find("#replay-writer")
  writer.value = writer.defaultValue = "2800"
  const speech = find("#replay-synthesis")
  speech.value = speech.defaultValue = "500"
  await hook.mounted()
  assert.equal(find("[data-first-playback='0']").textContent, "7.3 s")
  assert.match(find("[data-outcome]").textContent, /4.0 s earlier/)
  writer.value = "1000"
  await hook.refresh()
  assert.equal(find("[data-delay='1']").style.width, "12.5%")
  assert.match(find("[data-outcome]").textContent, /same time/)
  await hook.reset()
  assert.equal(find("[data-first-playback='1']").textContent, "3.3 s")
  hook.destroyed()
})
