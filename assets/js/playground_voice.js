import {captureModule} from "./playground_voice_capture.js"

const OUTPUT_RATE = 24000
const INPUT_RATE = {openai: 24000, gemini: 16000}
const MAX_SOCKET_BACKLOG = 128 * 1024

function socketUrl(path) {
  if (!path) throw new Error("Select a voice target first.")
  const url = new URL(path, window.location.href)
  if (url.protocol === "http:") url.protocol = "ws:"
  if (url.protocol === "https:") url.protocol = "wss:"
  const protocol = window.location.protocol === "https:" ? "wss:" : "ws:"
  if (url.protocol !== protocol || url.host !== window.location.host || url.username || url.password) {
    throw new Error("Voice requires a connection to this playground.")
  }
  return url
}

function setupMessage(protocol, instructions, transcript) {
  if (protocol === "gemini") {
    const setup = {generationConfig: {responseModalities: ["AUDIO"]}}
    if (instructions) setup.systemInstruction = {parts: [{text: instructions}]}
    if (transcript) setup.outputAudioTranscription = {}
    return {setup}
  }
  const format = {type: "audio/pcm", rate: OUTPUT_RATE}
  const session = {
    type: "realtime", output_modalities: ["audio"],
    audio: {input: {format, turn_detection: {type: "server_vad", create_response: true, interrupt_response: true}}, output: {format}},
  }
  if (instructions) session.instructions = instructions
  return {type: "session.update", session}
}

function microphoneMessage(protocol, bytes) {
  // A capture chunk is only 20ms (at most 960 bytes).
  const data = btoa(String.fromCharCode(...new Uint8Array(bytes)))
  if (protocol === "openai") return {type: "input_audio_buffer.append", audio: data}
  return {realtimeInput: {audio: {data, mimeType: "audio/pcm;rate=16000"}}}
}

async function loadWorklet(context) {
  const url = URL.createObjectURL(new Blob([captureModule], {type: "text/javascript"}))
  try {
    await context.audioWorklet.addModule(url)
  } finally {
    URL.revokeObjectURL(url)
  }
}

function stopTracks(stream) {
  stream?.getTracks().forEach(track => track.stop())
}

function startError(error) {
  if (error.name === "NotAllowedError") return "Microphone access was denied. Allow it in your browser and start again."
  if (error.name === "NotFoundError") return "No microphone found. Connect one and start again."
  if (error.name === "NotReadableError") return "Your microphone is unavailable. Check the device and start again."
  return error.message || "Could not start voice. Try again."
}

class VoiceSession {
  constructor(elements, settings, stopped) {
    this.ui = elements
    this.settings = settings
    this.stopped = stopped
    this.active = true
    this.ready = false
    this.playing = new Map()
    this.playAt = 0
    this.nextTranscript = true
  }

  async start() {
    try {
      const {url, protocol} = this.settings
      const endpoint = socketUrl(url)
      if (protocol === "gemini" && ["input", "output", "both"].includes(this.settings.capture)) {
        endpoint.searchParams.set("capture_audio", this.settings.capture)
      }
      const rate = INPUT_RATE[protocol]
      if (!rate) throw new Error("Select an OpenAI Realtime or Gemini Live target.")
      if (!navigator.mediaDevices?.getUserMedia || !window.AudioContext || !window.AudioWorkletNode) {
        throw new Error("Voice needs microphone access in a browser on HTTPS or localhost.")
      }

      this.ui.status.textContent = "Waiting for microphone access…"
      this.context = new AudioContext()
      // Resume from the click so browsers with an autoplay policy allow output.
      // A late permission grant must release its stream if the user has stopped.
      await Promise.all([
        this.context.resume(),
        loadWorklet(this.context),
        navigator.mediaDevices.getUserMedia({audio: {channelCount: 1, echoCancellation: true, noiseSuppression: true}})
          .then(stream => {
            if (!this.active) return stopTracks(stream)
            this.stream = stream
            stream.getAudioTracks().forEach(track => track.addEventListener("ended", () => this.stop("Microphone disconnected."), {once: true}))
          }),
      ])
      if (!this.active) return
      this.ui.status.textContent = "Connecting…"
      this.capture = new AudioWorkletNode(this.context, "dodo-voice-capture", {
        channelCount: 1, channelCountMode: "explicit", outputChannelCount: [1], processorOptions: {rate},
      })
      this.source = this.context.createMediaStreamSource(this.stream)
      this.filter = this.context.createBiquadFilter()
      this.filter.type = "lowpass"
      this.filter.frequency.value = Math.min(rate, this.context.sampleRate) * 0.45
      this.filter.Q.value = Math.SQRT1_2
      this.source.connect(this.filter).connect(this.capture)
      // The processor emits silence on the audio graph. Captured PCM travels
      // through its message port, so the microphone never feeds the speakers.
      this.capture.connect(this.context.destination)
      this.capture.port.onmessage = ({data}) => {
        if (!this.active || !this.ready || this.socket.readyState !== WebSocket.OPEN) return
        if (this.socket.bufferedAmount > MAX_SOCKET_BACKLOG) return this.stop("Connection too slow for live audio. Start again.")
        this.send(microphoneMessage(protocol, data))
      }
      this.capture.onprocessorerror = () => this.stop("Microphone processing stopped. Start again.")
      this.socket = new WebSocket(endpoint)
      this.socket.binaryType = "arraybuffer"
      this.socket.onopen = () => {
        if (protocol === "gemini") this.configure()
      }
      this.socket.onmessage = ({data}) => {
        if (!this.active) return
        try {
          const json = typeof data === "string" ? data : new TextDecoder().decode(data)
          const event = JSON.parse(json)
          if (event.error) return this.stop(event.error.message || "The provider ended this voice session.")
          if (protocol === "openai") this.openAIEvent(event)
          else this.geminiEvent(event)
        } catch {
          this.stop("Could not read audio from the provider. Start again.")
        }
      }
      this.socket.onerror = () => this.stop("Voice connection failed. Check the selected target and start again.")
      this.socket.onclose = ({reason}) => this.stop(reason || "Voice connection closed.")
    } catch (error) {
      this.stop(startError(error))
    }
  }

  send(message) {
    if (this.active && this.socket?.readyState === WebSocket.OPEN) this.socket.send(JSON.stringify(message))
  }

  configure() {
    this.send(setupMessage(this.settings.protocol, this.settings.instructions, Boolean(this.ui.transcript)))
  }

  listen() {
    this.ready = true
    this.ui.status.textContent = "Listening"
  }

  openAIEvent(event) {
    switch (event.type) {
      case "session.created": this.configure(); break
      case "session.updated": this.listen(); break
      case "input_audio_buffer.speech_started":
        this.interrupt()
        break
      case "response.created":
        this.nextTranscript = true
        break
      case "response.output_audio.delta":
      case "response.audio.delta":
        if (event.item_id !== this.interruptedItem) {
          this.play(event.delta, OUTPUT_RATE, event.item_id, event.content_index ?? 0)
        }
        break
      case "response.output_audio_transcript.delta":
      case "response.audio_transcript.delta":
        if (event.item_id !== this.interruptedItem) this.transcribe(event.delta)
        break
      case "response.done":
        if (event.response?.status === "failed") this.stop(event.response.status_details?.error?.message || "The voice response failed.")
        break
    }
  }

  geminiEvent(event) {
    if (event.setupComplete || event.setup_complete) this.listen()
    const content = event.serverContent || event.server_content
    if (!content) return
    if (content.interrupted) this.interrupt()
    const parts = (content.modelTurn || content.model_turn)?.parts || []
    for (const part of parts) {
      const audio = part.inlineData || part.inline_data
      const mime = audio?.mimeType || audio?.mime_type || ""
      if (audio?.data && /^audio\/pcm\b/i.test(mime)) {
        const rate = /;\s*rate=(\d+)/i.exec(mime)
        this.play(audio.data, rate ? Number(rate[1]) : OUTPUT_RATE)
      }
    }
    const transcript = content.outputTranscription || content.output_transcription
    if (transcript?.text) this.transcribe(transcript.text)
    if (content.turnComplete || content.turn_complete) this.nextTranscript = true
  }

  transcribe(text) {
    if (!this.ui.transcript || !text) return
    if (this.nextTranscript) this.ui.transcript.textContent = ""
    this.nextTranscript = false
    this.ui.transcript.textContent += text
  }

  play(encoded, rate, item, contentIndex) {
    const raw = atob(encoded)
    if (raw.length === 0) return
    if (raw.length % 2 || rate < 8000 || rate > 96000) throw new Error("Invalid PCM audio")
    const context = this.context
    const buffer = context.createBuffer(1, raw.length / 2, rate)
    const samples = buffer.getChannelData(0)
    for (let i = 0; i < samples.length; i++) {
      const bits = raw.charCodeAt(i * 2) | (raw.charCodeAt(i * 2 + 1) << 8)
      samples[i] = (bits >= 32768 ? bits - 65536 : bits) / 32768
    }
    const start = Math.max(this.playAt, context.currentTime)
    if (start - context.currentTime > 120) return this.stop("Too much audio queued. Start a new voice session.")
    const source = context.createBufferSource()
    source.buffer = buffer
    source.connect(context.destination)
    if (this.item !== item || this.contentIndex !== contentIndex) {
      this.item = item
      this.contentIndex = contentIndex
      this.itemSeconds = 0
    }
    this.playing.set(source, {start, item, contentIndex, offset: this.itemSeconds || 0, duration: buffer.duration})
    this.itemSeconds = (this.itemSeconds || 0) + buffer.duration
    this.playAt = start + buffer.duration
    source.onended = () => {
      this.playing.delete(source)
      source.disconnect()
      if (this.active && this.playing.size === 0) this.ui.status.textContent = "Listening"
    }
    source.start(start)
    this.ui.status.textContent = "Speaking"
  }

  interrupt() {
    // Tell OpenAI how much of the interrupted item reached the speakers,
    // including audio played before the first still-scheduled chunk.
    const first = this.playing.values().next().value
    if (first?.item && this.settings.protocol === "openai") {
      const heard = first.offset + Math.max(0, Math.min(first.duration, this.context.currentTime - first.start))
      this.send({type: "conversation.item.truncate", item_id: first.item,
        content_index: first.contentIndex, audio_end_ms: Math.floor(heard * 1000)})
      this.interruptedItem = first.item
    }
    this.clearPlayback()
    this.nextTranscript = true
    this.ui.status.textContent = "Listening"
  }

  clearPlayback() {
    for (const source of this.playing.keys()) {
      source.onended = null
      source.stop()
      source.disconnect()
    }
    this.playing.clear()
    this.playAt = 0
  }

  stop(message) {
    if (!this.active) return
    this.active = false
    this.ready = false
    stopTracks(this.stream)
    if (this.capture) {
      this.capture.port.onmessage = this.capture.onprocessorerror = null
      this.capture.port.close()
      this.capture.disconnect()
    }
    this.source?.disconnect()
    this.filter?.disconnect()
    this.clearPlayback()
    if (this.socket) {
      this.socket.onmessage = this.socket.onclose = this.socket.onerror = this.socket.onopen = null
      this.socket.close()
    }
    if (this.context && this.context.state !== "closed") this.context.close().catch(() => {})
    this.stopped(message)
  }
}

export const PlaygroundVoice = {
  mounted() {
    this.ui = Object.fromEntries(["start", "stop", "status", "transcript", "capture"].map(name =>
      [name, this.el.querySelector(`[data-voice-${name}]`)]))
    if (this.ui.capture) this.ui.capture.value = "off"
    this.onStart = () => {
      if (this.session) return
      const settings = this.settings()
      if (this.ui.capture) this.ui.capture.disabled = true
      this.ui.start.disabled = true
      this.ui.stop.disabled = false
      if (this.ui.transcript) this.ui.transcript.textContent = ""
      this.session = new VoiceSession(this.ui, settings, message => {
        this.session = null
        if (this.ui.capture) {
          this.ui.capture.value = "off"
          this.ui.capture.disabled = false
        }
        this.ui.start.disabled = false
        this.ui.stop.disabled = true
        this.ui.status.textContent = message
      })
      this.session.start()
    }
    this.onStop = () => this.session?.stop("Voice stopped.")
    this.ui.start.addEventListener("click", this.onStart)
    this.ui.stop.addEventListener("click", this.onStop)
    this.ui.stop.disabled = true
    window.addEventListener("pagehide", this.onStop)
  },

  settings() {
    const {url, protocol, instructions} = this.el.dataset
    return {url, protocol, instructions, capture: this.ui.capture?.value}
  },

  updated() {
    if (!this.session) return
    const before = this.session.settings
    const after = this.settings()
    if (before.url !== after.url || before.protocol !== after.protocol) {
      this.session.stop("Voice target changed. Start a new session.")
    }
  },

  disconnected() { this.session?.stop("Playground disconnected. Start voice again after reconnecting.") },

  destroyed() {
    this.onStop()
    this.ui.start.removeEventListener("click", this.onStart)
    this.ui.stop.removeEventListener("click", this.onStop)
    window.removeEventListener("pagehide", this.onStop)
  },
}
