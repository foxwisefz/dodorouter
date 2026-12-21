import {test} from "node:test"
import assert from "node:assert/strict"
import review, {schedule, shortcut} from "../experience_review.js"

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

test("review shortcuts switch clips and scenarios without ever casting votes", () => {
  assert.equal(shortcut({key:"a"}), "A")
  assert.equal(shortcut({key:"F"}), "F")
  assert.equal(shortcut({key:"Escape"}), "stop")
  assert.equal(shortcut({key:"ArrowRight"}), "next")
  assert.equal(shortcut({key:"ArrowLeft"}), "previous")
  for (const ignored of [{key:"a", metaKey:true}, {key:"a", ctrlKey:true}, {key:"a",repeat:true},
    {key:"a", isComposing:true}, {key:"Enter"}, {key:"a",altKey:true}, {key:"a",defaultPrevented:true}]) {
    assert.equal(shortcut(ignored), null)
  }
})

test("switching letters stops the previous clip before playing and never overlaps", () => {
  const calls = []
  const listeners = {}
  const buttons = new Map()
  for (const letter of ["A","B"]) {
    const player = {letter}
    const button = {
      dataset:{}, hasAttribute:key => key === "data-play", focus(){},
      closest:key => key === "button" ? button : player,
      click:() => listeners.click({target:button})
    }
    buttons.set(letter,button)
  }
  const el = {
    querySelector(selector) {
      if (!selector.includes("data-play")) return {dataset:{case:"1"}}
      return buttons.get(selector.match(/aria-keyshortcuts="(.)"/)[1])
    },
    addEventListener(key, handler) { listeners[key] = handler },
    closest:() => null
  }
  const hook = {
    ...review, el,
    play(player) { calls.push("play " + player.letter); this.player = player },
    stop() { if (this.player) calls.push("stop " + this.player.letter); this.player = null }
  }
  hook.mounted()
  for (const key of ["a","b","b","a","Escape"]) listeners.keydown({key,target:el,preventDefault(){}})
  assert.deepEqual(calls, ["play A","stop A","play B","stop B","play A","stop A"])
})
