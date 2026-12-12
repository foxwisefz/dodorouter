// Server-side JavaScript, Node 20+. No packages or implicit model calls.

export function createClient({router, apiKey, session_id, baseURL = "https://api.dodorouter.com", fetch = globalThis.fetch}) {
  if (!router || !apiKey) throw new TypeError("A router slug and router API key are required")
  const endpoint = new URL(`/r/${encodeURIComponent(router)}/v1/events`, baseURL)

  function prepare(name, fields = {}) {
    const {
      session_id: session = session_id, event_id = globalThis.crypto.randomUUID(), occurred_at = new Date().toISOString(),
      span_id, parent_span_id, cause_id, request_id, attributes, ...extra
    } = fields
    if (!session || !name) throw new TypeError("Each event requires a name and session_id")
    return {name, session_id: session, event_id, occurred_at, span_id, parent_span_id, cause_id, request_id,
      attributes: {...extra, ...attributes}}
  }

  async function send(events, {signal} = {}) {
    if (!Array.isArray(events) || events.length < 1 || events.length > 100) {
      throw new RangeError("Send 1 to 100 prepared events per batch")
    }
    const response = await fetch(endpoint, {
      method: "POST",
      headers: {authorization: `Bearer ${apiKey}`, "content-type": "application/json"},
      body: JSON.stringify({events}), signal, redirect: "error"
    })
    if (!response.ok) throw new Error(`Event ingestion failed (HTTP ${response.status})`)
    return response.json()
  }

  return {prepare, send, event: (name, fields, options) => send([prepare(name, fields)], options)}
}

function millis(value, field) {
  if (!Number.isSafeInteger(value) || value < 0) throw new RangeError(`Invalid ${field}, expected nonnegative whole milliseconds`)
  return value
}

function endOf(events, start) {
  return events.reduce((end, event) => Math.max(end, event.offset_ms + (event.duration_ms ?? 0)), start)
}

function summary(events, start) {
  const count = name => events.filter(e => e.name === name).length
  return {
    last_event_ms: endOf(events, start),
    first_playback_ms: events.find(e => e.name === "playback.started")?.offset_ms ?? null,
    interruptions: count("playback.interrupted"),
    discarded: count("playback.discarded")
  }
}

function compare(observed, alternative) {
  return Object.fromEntries(Object.entries(observed).map(([key, before]) => {
    const after = alternative[key]
    const delta = before == null || after == null ? null : after - before
    return [key, {observed: before, alternative: after, delta}]
  }))
}

// Only explicitly selected external inputs cross the fork. In particular,
// old program decisions must never silently become inputs to the new policy.
export async function replaySession(trace, {
  isInput, application, forkAtMs = 0, overrides = {}, effects = {}, maxSteps = 100000
}) {
  if (!trace.session_id || !Array.isArray(trace.events) || trace.next_offset != null || trace.truncated) {
    throw new TypeError("Replay requires a complete session trace")
  }
  if (typeof isInput !== "function" || typeof application !== "function") {
    throw new TypeError("Provide an isInput predicate and an application factory")
  }
  if (!Number.isSafeInteger(maxSteps) || maxSteps < 1) throw new TypeError("Invalid maxSteps")
  const original = structuredClone(trace.events)
  for (const e of original) {
    millis(e.offset_ms, "offset_ms")
    millis(e.duration_ms ?? 0, "duration_ms")
    e.evidence = "observed"
  }
  original.sort((a, b) => a.offset_ms - b.offset_ms)
  let time = millis(forkAtMs, "forkAtMs")
  if (time > (trace.duration_ms ?? endOf(original, 0))) throw new RangeError("forkAtMs exceeds the trace duration")

  // A completed request may be stamped with its start time. Reconstruct
  // just its identity and elapsed time when it was still running at the cut.
  const events = original.filter(e => e.offset_ms < forkAtMs).map(event => {
    if (event.offset_ms + (event.duration_ms ?? 0) <= forkAtMs) return event
    const {name, id, offset_ms, track, span_id, parent_span_id, request_id, log_id, cause_id, router} = event
    return {name, id, offset_ms, track, span_id, parent_span_id, request_id, log_id, cause_id, router,
      duration_ms: forkAtMs - offset_ms, status: "in_progress", evidence: "observed"}
  })
  const history = structuredClone(events)
  const observed = original.slice(history.length)
  const inputs = observed.filter(event => {
    const selected = isInput(structuredClone(event))
    if (typeof selected !== "boolean") throw new TypeError("isInput must return a boolean")
    return selected
  })

  let cause, index = 0, scheduled = 0
  const timers = []
  const ids = new Set(original.map(e => e.id))

  function record(name, attributes, fields, evidence) {
    const {track = "application", cause_id = cause, duration_ms = 0, ...links} = fields
    let id = `fork:${events.length}`
    while (ids.has(id)) id += "-"
    ids.add(id)
    events.push({...links, name, id, offset_ms: time, duration_ms: millis(duration_ms, "duration_ms"),
      attributes: structuredClone(attributes), cause_id, track, evidence})
    return id
  }

  function emit(name, attributes = {}, fields = {}) {
    return record(name, attributes, fields, "simulated")
  }

  // Timers run in insertion order at a shared instant. An observed input at
  // that instant always wins, so a speech event can still cancel a timer.
  function after(delay, callback) {
    if (++scheduled + inputs.length > maxSteps) throw new RangeError("Replay exceeded maxSteps")
    const at = millis(time + millis(delay, "delay"), "scheduled time")
    const timer = {at, callback, cause}
    let lo = 0, hi = timers.length
    while (lo < hi) {
      const mid = (lo + hi) >>> 1
      if (timers[mid].at > at) lo = mid + 1
      else hi = mid
    }
    timers.splice(lo, 0, timer)
    return () => { timer.callback = null }
  }

  // Application-owned adapters are opt-in and may incur real charges. Await
  // the call, then enqueue its result using measured latency on the trace clock.
  async function invoke(name, payload, onResult) {
    if (!Object.hasOwn(effects, name) || typeof effects[name] !== "function") {
      throw new TypeError(`No adapter for ${name}`)
    }
    const start = performance.now()
    const result = await effects[name](payload)
    const latency_ms = Math.round(performance.now() - start)
    after(latency_ms, async () => {
      cause = record(`${name}.completed`, {latency_ms}, {}, "recomputed")
      await onResult(result)
    })
  }

  if (inputs.length > maxSteps) throw new RangeError("Replay exceeded maxSteps")
  const onInput = await application({
    session_id: trace.session_id, history, overrides: structuredClone(overrides),
    now: () => time, after, emit, invoke
  })
  if (typeof onInput !== "function") throw new TypeError("application must return an input handler")

  while (index < inputs.length || timers.length) {
    const next = inputs[index]
    if (next && (!timers.length || next.offset_ms <= timers.at(-1).at)) {
      index++
      time = next.offset_ms
      cause = next.id
      events.push(next)
      await onInput(structuredClone(next))
    } else {
      const timer = timers.pop()
      if (!timer.callback) continue
      time = timer.at
      cause = timer.cause
      await timer.callback()
    }
  }

  return {
    session_id: trace.session_id, fork_at_ms: forkAtMs, events,
    duration_ms: endOf(events, forkAtMs),
    comparison: compare(summary(observed, forkAtMs), summary(events.slice(history.length), forkAtMs))
  }
}

export async function replayBatch(traces, options) {
  const results = []
  for await (const trace of traces) results.push(await replaySession(trace, options))
  return results
}

// Play only captured microphone input into a caller-provided detector or live session.
export async function replayMicrophone(trace, {
  readWav, onFrame, now = () => performance.now(),
  sleep = ms => new Promise(resolve => setTimeout(resolve, ms)), frameMs = 20
}) {
  if (trace.truncated || trace.next_offset != null || !Array.isArray(trace.events)) {
    throw new Error("Load the complete timeline before microphone replay")
  }
  if (!Number.isInteger(frameMs) || frameMs < 10 || frameMs > 100) {
    throw new RangeError("Choose a frame size from 10 to 100 ms")
  }
  const clips = trace.events.filter(e => e.name === "audio.input" && e.track === "microphone")
  if (!clips.length) throw new Error("No microphone audio in this trace")
  const frames = []
  let bytes = 0
  for (const event of clips) {
    if (event.status !== "saved") throw new Error("Cannot replay partial or unavailable microphone audio")
    if (!Number.isFinite(event.offset_ms) || event.offset_ms < 0 || event.attributes?.timing === "approximate") {
      throw new Error("Missing microphone start time")
    }
    const wav = await readWav(event)
    if (!(wav instanceof Uint8Array) || wav.length <= 44 || wav.length % 2) throw new Error("Invalid WAV")
    bytes += wav.length
    if (bytes > 64 * 1024 * 1024) throw new RangeError("Microphone replay exceeds 64 MiB")
    const header = new DataView(wav.buffer, wav.byteOffset, 44)
    const tag = i => String.fromCharCode(...wav.subarray(i, i + 4))
    const rate = header.getUint32(24, true)
    if (tag(0) !== "RIFF" || tag(8) !== "WAVE" || tag(12) !== "fmt " || tag(36) !== "data" ||
        header.getUint16(20, true) !== 1 || header.getUint16(22, true) !== 1 ||
        header.getUint16(34, true) !== 16 || header.getUint32(40, true) !== wav.length - 44 ||
        rate < 8000 || rate > 48000) throw new Error("Expected a Dodo mono PCM16 WAV")
    const size = 2 * Math.round(rate * frameMs / 1000)
    for (let pos = 44; pos < wav.length; pos += size) {
      frames.push({event, rate, pcm: wav.subarray(pos, pos + size),
        offset_ms: event.offset_ms + (pos - 44) * 500 / rate})
    }
  }
  frames.sort((a, b) => a.offset_ms - b.offset_ms)
  const start = now()
  for (const frame of frames) {
    const delay = start + frame.offset_ms - now()
    if (delay > 0) await sleep(delay)
    await onFrame(frame)
  }
  return {clips: clips.length, frames: frames.length}
}
