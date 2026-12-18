import {test} from "node:test"
import assert from "node:assert/strict"
import {schedule} from "../experience_review.js"

function fixture() {
  const scheduled = []
  const context = {
    currentTime: 11,
    createBufferSource() {
      return {
        connect() {},
        start(when) { scheduled.push(when) },
        stop() { scheduled.pop() },
        disconnect() {}
      }
    }
  }
  return {context, scheduled}
}

test("the recorded wait starts after decoding and is part of playback progress", () => {
  const {context, scheduled} = fixture()
  const track = schedule(context, {duration: 6}, "4000")
  assert.deepEqual(scheduled, [15])
  assert.equal(track.waiting, true)
  context.currentTime = 14
  assert.equal(track.fraction, .3)
  context.currentTime = 15
  assert.equal(track.waiting, false)
  context.currentTime = 30
  assert.equal(track.fraction, 1)
})

test("skip cancels the pending source before replaying immediately", () => {
  const {context, scheduled} = fixture()
  const clip = {duration: 3}
  const original = schedule(context, clip, 5000)
  context.currentTime = 12
  original.stop()
  const immediate = schedule(context, clip, 0)
  assert.deepEqual(scheduled, [12])
  assert.equal(immediate.waiting, false)
})
