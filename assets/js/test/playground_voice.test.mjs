import {test} from "node:test"
import assert from "node:assert/strict"
import vm from "node:vm"
import {setImmediate as settle} from "node:timers/promises"
import {PlaygroundVoice} from "../playground_voice.js"
import {captureModule} from "../playground_voice_capture.js"

test("the audio worklet preserves sample rate, duration and PCM16LE across rendering blocks", () => {
  for (const rate of [16000, 24000]) {
    const chunks = []
    let Processor
    vm.runInNewContext(captureModule, {
      sampleRate: 44100, registerProcessor: (_name, ctor) => Processor = ctor,
      AudioWorkletProcessor: class { port = {postMessage: data => chunks.push(data)} },
    })
    const capture = new Processor({processorOptions: {rate}})
    // 100ms at a device rate with a fractional conversion ratio.
    for (let i = 0; i < 4410; i += 128) {
      capture.process([[new Float32Array(Math.min(128, 4410 - i)).fill(-0.5)]])
    }
    assert.equal(chunks.length, 5)
    assert.equal(chunks[0].byteLength, rate / 50 * 2)
    assert.equal(new DataView(chunks[0]).getInt16(0, true), -16384)
  }
})

function browser(t, {protocol = "openai", permission} = {}) {
  const win = new EventTarget()
  win.location = new URL("https://dodo.test/playground")
  const audio = [], sockets = [], processors = []
  class AudioNode {
    connect(node) { return node }
    disconnect() { this.disconnected = true }
  }
  class Context {
    constructor() {
      audio.push(this)
      this.currentTime = 0
      this.sampleRate = 48000
      this.speakers = []
      this.audioWorklet = {addModule: async () => {}}
      this.destination = new AudioNode()
    }
    async resume() {}
    async close() { this.state = "closed" }
    createMediaStreamSource() { return new AudioNode() }
    createBiquadFilter() { return Object.assign(new AudioNode(), {frequency: {}, Q: {}}) }
    createBuffer(_, samples, rate) {
      const values = new Float32Array(samples)
      return {duration: samples / rate, getChannelData: () => values}
    }
    createBufferSource() {
      const source = Object.assign(new AudioNode(), {
        start(at) { this.startTime = at },
        stop() { this.stopped = true },
      })
      this.speakers.push(source)
      return source
    }
  }
  class Processor extends AudioNode {
    constructor(_context, _id, opts) {
      super()
      processors.push(this)
      this.rate = opts.processorOptions.rate
      this.port = {close() {}}
    }
  }
  class Socket {
    static OPEN = 1
    constructor(url) { this.url = url; this.sent = []; sockets.push(this) }
    open() { this.readyState = 1; this.onopen() }
    event(event, binary = false) {
      const json = JSON.stringify(event)
      this.onmessage({data: binary ? new TextEncoder().encode(json).buffer : json})
    }
    send(data) { this.sent.push(JSON.parse(data)) }
    close() { this.closed = true }
  }
  const track = new EventTarget()
  track.stop = () => { track.stopped = true }
  const media = {getTracks: () => [track], getAudioTracks: () => [track]}
  let requests = 0
  const mediaDevices = {getUserMedia() { requests++; return permission || Promise.resolve(media) }}
  Object.assign(win, {AudioContext: Context, AudioWorkletNode: Processor})
  for (const [key, value] of Object.entries({window: win, navigator: {mediaDevices}, WebSocket: Socket, AudioContext: Context, AudioWorkletNode: Processor})) {
    const original = Object.getOwnPropertyDescriptor(globalThis, key)
    Object.defineProperty(globalThis, key, {value, configurable: true})
    t.after(() => original ? Object.defineProperty(globalThis, key, original) : delete globalThis[key])
  }
  const ui = Object.fromEntries(["start", "stop", "status", "transcript"].map(key => [key, new EventTarget()]))
  if (protocol === "gemini") ui.capture = {value: "off"}
  const dataset = {protocol, url: "/playground/voice?router_id=router", instructions: "Be concise."}
  const hook = {...PlaygroundVoice, el: {dataset, querySelector: selector => ui[selector.slice(12, -1)]}}
  hook.mounted()
  return {
    hook, ui, media, track, audio, sockets, processors, requests: () => requests,
    async start() { ui.start.dispatchEvent(new Event("click")); await settle(); sockets[0]?.open() },
  }
}

test("OpenAI starts on a gesture, waits for setup, then uploads, plays and truncates at actual playback time", async t => {
  const b = browser(t)
  assert.equal(b.requests(), 0)
  await b.start()
  const [socket] = b.sockets
  assert.equal(socket.url.protocol, "wss:")
  assert.equal(socket.sent.length, 0)
  socket.event({type: "session.created"})
  assert.equal(socket.sent[0].session.instructions, "Be concise.")
  const mic = () => b.processors[0].port.onmessage({data: new Uint8Array([0, 0, 1, 2]).buffer})
  mic()
  assert.equal(socket.sent.length, 1)
  socket.event({type: "session.updated"})
  mic()
  assert.deepEqual(socket.sent[1], {type: "input_audio_buffer.append", audio: "AAABAg=="})
  assert.equal(b.processors[0].rate, 24000)
  socket.event({type: "response.output_audio.delta", item_id: "asst", content_index: 0, delta: btoa("\0".repeat(4800))})
  assert.equal(b.audio[0].speakers[0].buffer.duration, 0.1)
  socket.event({type: "response.output_audio_transcript.delta", item_id: "asst", delta: "Hello"})
  assert.equal(b.ui.transcript.textContent, "Hello")
  b.audio[0].currentTime = 0.05
  socket.event({type: "input_audio_buffer.speech_started"})
  assert.equal(b.audio[0].speakers[0].stopped, true)
  assert.deepEqual(socket.sent.at(-1), {type: "conversation.item.truncate", item_id: "asst", content_index: 0, audio_end_ms: 50})
  b.hook.el.dataset.instructions = "Instructions for the next conversation."
  b.hook.updated()
  assert.ok(!socket.closed && !b.track.stopped)
  b.hook.el.dataset.url = "/playground/voice?router_id=another"
  b.hook.updated()
  assert.ok(socket.closed && b.track.stopped)
  assert.equal(b.audio[0].state, "closed")
})

test("Gemini sends native setup, handles binary JSON and stops playback on interruption", async t => {
  const b = browser(t, {protocol: "gemini"})
  await b.start()
  const [socket] = b.sockets
  assert.equal(socket.url.searchParams.has("capture_audio"), false)
  assert.equal(socket.sent[0].setup.systemInstruction.parts[0].text, "Be concise.")
  assert.deepEqual(socket.sent[0].setup.generationConfig.responseModalities, ["AUDIO"])
  socket.event({setupComplete: {}}, true)
  b.processors[0].port.onmessage({data: new Uint8Array([0, 128]).buffer})
  assert.deepEqual(socket.sent[1], {realtimeInput: {audio: {mimeType: "audio/pcm;rate=16000", data: "AIA="}}})
  socket.event({serverContent: {modelTurn: {parts: [{inlineData: {mimeType: "audio/pcm;rate=24000", data: "AIA="}}]}, outputTranscription: {text: "Hi"}}}, true)
  assert.equal(b.audio[0].speakers[0].buffer.getChannelData(0)[0], -1)
  assert.equal(b.ui.transcript.textContent, "Hi")
  socket.event({serverContent: {interrupted: true}}, true)
  assert.ok(b.audio[0].speakers[0].stopped)
  b.hook.disconnected()
  assert.ok(socket.closed && b.track.stopped)
})

test("stopping during the permission prompt releases a late microphone grant", async t => {
  const grant = Promise.withResolvers()
  const b = browser(t, {permission: grant.promise})
  await b.start()
  b.hook.destroyed()
  grant.resolve(b.media)
  await settle()
  assert.ok(b.track.stopped)
  assert.equal(b.sockets.length, 0)
  assert.equal(b.audio[0].state, "closed")
})

test("a microphone error or rejected WebSocket releases the device and allows retry", async t => {
  const b = browser(t)
  await b.start()
  b.sockets[0].onerror()
  assert.ok(b.track.stopped)
  assert.equal(b.ui.start.disabled, false)
  assert.equal(b.ui.stop.disabled, true)
  assert.match(b.ui.status.textContent, /connection failed/i)
})

test("Gemini capture is explicit, fixed at start and resets when the session ends", async t => {
  const b = browser(t, {protocol: "gemini"})
  b.ui.capture.value = "output"
  await b.start()
  assert.equal(b.sockets[0].url.searchParams.get("capture_audio"), "output")
  assert.equal(b.ui.capture.disabled, true)
  b.hook.onStop()
  assert.equal(b.ui.capture.value, "off")
  assert.equal(b.ui.capture.disabled, false)
})
