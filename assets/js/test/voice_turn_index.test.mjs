import {test} from "node:test"
import assert from "node:assert/strict"
import {readingTurn} from "../voice_turn_index.js"

function turn(id, top, bottom) {
  return {id, getBoundingClientRect: () => ({top, bottom})}
}

test("the visible turn at the reading edge stays current throughout a long reply", () => {
  const long = turn("long", -1700, 400)
  const next = turn("next", 400, 500)
  assert.equal(readingTurn([long, next], 60, 800, 100), long)
  assert.equal(readingTurn([turn("previous", -100, 70), next], 60, 800, 100), next)
})

test("the index clears above and below the reading area and follows the last visible turn", () => {
  assert.equal(readingTurn([turn("above", -200, 50)], 60, 800, 100), null)
  assert.equal(readingTurn([turn("below", 810, 900)], 60, 800, 100), null)
  const last = turn("last", 40, 87)
  assert.equal(readingTurn([last], 60, 800, 100), last)
  assert.equal(readingTurn([], 60, 800, 100), null)
  assert.equal(readingTurn([turn("covered", 100, 900)], 880, 800, 900), null)
  const final = turn("final", 500, 780)
  assert.equal(readingTurn([turn("penultimate", -50, 500), final], 120, 800, 140, true), final)
})
