import {replaySession} from "../dodo.mjs"

export const exampleTrace = {
  session_id: "bedtime",
  duration_ms: 7300,
  events: [
    {id: "a", offset_ms: 0, name: "story.requested", track: "application"},
    {id: "b", offset_ms: 3000, name: "speech.detected", track: "microphone"},
    {id: "c", offset_ms: 3000, name: "story.generation.cancelled", cause_id: "b", track: "writing"},
    {id: "d", offset_ms: 4000, name: "story.requested", track: "application"},
    {id: "e", offset_ms: 6800, name: "story.sentence.ready", track: "writing"},
    {id: "f", offset_ms: 7300, name: "playback.started", track: "playback"}
  ]
}

// A repeated request joins the unfinished story when the writer is still active.
// Once playback has begun, speech always stops it.
export function walkbot({after, emit, overrides}) {
  let stopWriter, stopSynthesis, playing = false
  return event => {
    if (event.name === "speech.detected") {
      if (playing) {
        playing = false
        emit("playback.interrupted", {}, {track: "playback"})
      } else if (overrides.cancelOnSpeech && (stopWriter || stopSynthesis)) {
        stopWriter?.()
        stopSynthesis?.()
        stopWriter = stopSynthesis = null
        emit("story.generation.cancelled", {reason: "speech_detected"}, {track: "writing"})
      }
    }
    if (event.name !== "story.requested" || stopWriter || stopSynthesis || playing) return
    stopWriter = after(overrides.writerMs, () => {
      stopWriter = null
      const cause_id = emit("story.sentence.ready", {}, {track: "writing"})
      stopSynthesis = after(overrides.synthesisMs, () => {
        stopSynthesis = null
        playing = true
        emit("playback.started", {}, {track: "playback", cause_id})
      })
    })
  }
}

export function experiment(trace, cancelOnSpeech, {writerMs = 2800, synthesisMs = 500} = {}) {
  if (!trace.events.some(event => event.name === "story.requested")) {
    throw new Error("This example needs a story.requested event. Adapt the input selector to your application.")
  }
  return replaySession(trace, {
    application: walkbot,
    isInput: event => ["story.requested", "speech.detected"].includes(event.name),
    overrides: {writerMs, synthesisMs, cancelOnSpeech}
  })
}
