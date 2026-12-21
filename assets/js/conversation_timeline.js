const tracks = new Map([
  ["microphone", ["Microphone", "hero-microphone"]],
  ["model", ["Model", "hero-sparkles"]],
  ["tools", ["Tools", "hero-wrench-screwdriver"]],
  ["writing", ["Writing", "hero-pencil-square"]],
  ["synthesis", ["Synthesis", "hero-signal"]],
  ["playback", ["Device", "hero-speaker-wave"]],
  ["memory", ["Memory", "hero-circle-stack"]],
  ["application", ["Application", "hero-code-bracket"]]
])
const clipPath = /^\/logs\/[a-zA-Z0-9_-]+\/audio\/(input|output)$/
const clamp = (value, min, max) => Math.max(min, Math.min(value, max))
const ms = value => Number.isFinite(value) && value > 0 ? Math.round(value) : 0

export function timecode(value) {
  const total = ms(value)
  const pad = n => String(n).padStart(2, "0")
  const hours = Math.floor(total / 3600000)
  return (hours ? hours + ":" : "") + pad(Math.floor(total / 60000) % 60) + ":" +
    pad(Math.floor(total / 1000) % 60) + "." + String(total % 1000).padStart(3, "0")
}

export function rulerTicks(duration, width) {
  const desired = duration / Math.max(1, Math.floor(width / 84))
  const unit = desired < 60000 ? 1 : desired < 3600000 ? 60000 : 3600000
  const scale = unit * 10 ** Math.floor(Math.log10(Math.max(1,desired / unit)))
  const step = [1,2,5,10].find(mult => mult * scale >= desired) * scale
  const ticks = []
  for (let at = 0; at <= duration; at += step) {
    const x = at * width / Math.max(1,duration)
    const text = step < 1000 ? timecode(at) : timecode(at).slice(0,-4)
    if (at === duration || x <= width - 42) ticks.push({text, x})
  }
  return {ticks, pixels: duration ? step * width / duration : width}
}

export function requestIndex(events) {
  return new Map(events.filter(e => e.name === "request" && e.log_id && e.id === e.log_id)
    .map(e => [e.log_id,e]))
}

export function requestPath(logId, status, location) {
  const query = new URLSearchParams(location.search)
  const back = new URLSearchParams()
  const target = new URLSearchParams()
  for (const key of ["application_id","q","page","filter","previews","focus","router_id","first","last"]) {
    if (query.has(key)) back.set(key,query.get(key))
  }
  back.set("request_id",logId)
  if (back.has("application_id")) target.set("application_id",back.get("application_id"))
  if (status === "fallback" || status === "error") target.set("tab","trace")
  target.set("return_to",location.pathname + "?" + back + "#conversation-player")
  return "/logs/" + encodeURIComponent(logId) + "?" + target
}

export function requestFacts(event, attempts) {
  const attrs = event.attributes || {}
  const delay = value => Number.isFinite(value) ? value + " ms" : null
  return [
    ["Status",event.status], ["Route",event.router], ["Model",event.label !== attrs.call_type && event.label],
    ["Provider",attrs.provider], [attrs.timing === "first observation through log time" ? "Observed span" : "Duration",
      event.duration_ms > 0 && delay(event.duration_ms)],
    ["First audio",delay(attrs.first_audio_ms)], ["First byte",delay(attrs.ttfb_ms)],
    ["Attempts",attempts > 0 && String(attempts)],
    ["Cost",Number.isFinite(attrs.cost_usd) ? "$" + Number(attrs.cost_usd.toPrecision(4)) : null]
  ].filter(([,v]) => typeof v === "string" && v.length)
}

export function traceData(trace) {
  let duration = ms(trace.duration_ms)
  const events = trace.events.map(event => {
    const offset_ms = ms(event.offset_ms)
    const duration_ms = ms(event.duration_ms)
    duration = Math.max(duration, offset_ms + duration_ms)
    return {...event, offset_ms, duration_ms,
      label: event.label || event.name || "Event",
      track: tracks.has(event.track) ? event.track : "application",
      audio_url: typeof event.audio_url === "string" && clipPath.test(event.audio_url) ? event.audio_url : null
    }
  }).sort((a,b) => a.offset_ms - b.offset_ms)
  return {events, duration, truncated:trace.truncated}
}

// Pack intervals into lanes in time order. Point events reserve a minimum
// target and can use any free space on their right for a visible caption.
export function slots(events, duration, width) {
  const rows = []
  const scale = width / Math.max(1, duration)
  return events.map(event => {
    const span = event.duration_ms * scale
    const size = Math.min(width, Math.max(18, span))
    const x = clamp(event.offset_ms * scale - (span < 18 ? size / 2 : 0), 0, width - size)
    const available = rows.findIndex(prev => prev.x + prev.width + 3 <= x)
    const row = available < 0 ? rows.length : available
    if (rows[row]) rows[row].room = x - rows[row].x - 3
    const place = {event, x, width:size, row, room:width - x, point:span < 18}
    rows[row] = place
    return place
  })
}

function transcript(e) {
  return ["input_transcript","output_transcript"].includes(e.name) &&
    !e.event_id && typeof e.label === "string" && e.label !== e.name && e.label.trim().length > 0
}

export function voiceTracks(events) {
  const captions = events.filter(transcript)
  const playable = events.filter(e => e.audio_url && e.duration_ms)
  const microphones = playable.filter(e => e.track === "microphone").length
  const recordings = playable.filter(e => e.track === "model" && e.name === "audio.output")
  const saved = new Set(recordings.map(e=>e.log_id))
  const missing = captions.filter(e=>e.name === "output_transcript" && e.log_id && !saved.has(e.log_id))
  const starts = new Map()
  for (const e of [...recordings,...missing]) if (!starts.has(e.log_id)) starts.set(e.log_id,e)
  const replies = [...starts.values()].sort((a,b)=>a.offset_ms-b.offset_ms)
  const cues = new Set([...recordings,...missing])
  const summary = []
  if (microphones) summary.push("Microphone recorded")
  if (recordings.length) summary.push(recordings.some(e=>e.status==="partial") ? "Model audio partially recorded" : "Model audio recorded")
  if (missing.length) summary.push(recordings.length ? "Some replies have transcripts only" : "Model replies · transcript only")
  else if (!recordings.length && events.some(e=>e.name==="first_reply_audio")) summary.push("Model audio unavailable")
  return {microphones, recordings:recordings.length, captions, replies, missing,
    cues:events.filter(e=>cues.has(e) || e.interruption), summary:summary.join("   ·   ")}
}

// Browser narration is opt-in. Never fall back to a remote speech service.
export class ReplyReader {
  constructor(synth, Utterance, failed) {
    this.synth = synth
    this.Utterance = Utterance
    this.failed = failed
    this.pending = new Set()
  }
  voice() {
    const voices = this.synth?.getVoices().filter(v=>v.localService === true) || []
    const language = globalThis.navigator?.language?.split("-")[0]
    return voices.find(v=>v.default) || voices.find(v=>v.lang?.split("-")[0] === language) || voices[0]
  }
  available() { return Boolean(this.Utterance && this.voice()) }
  start(cues,at) {
    this.stop()
    this.queue = cues.filter(e=>e.offset_ms >= at)
  }
  tick(at) {
    while (this.queue?.length && this.queue[0].offset_ms <= at) {
      const cue = this.queue.shift()
      if (cue.name !== "output_transcript" || cue.log_id !== this.log) this.clear()
      if (cue.name !== "output_transcript") continue
      try {
        const voice = this.voice()
        if (!voice) throw new Error()
        const speech = new this.Utterance(cue.label)
        speech.voice = voice
        speech.lang = voice.lang
        speech.onend = () => this.pending.delete(speech)
        speech.onerror = () => { if (this.pending.delete(speech)) this.failed() }
        this.log = cue.log_id
        this.pending.add(speech)
        this.synth.speak(speech)
      } catch {
        this.stop()
        this.failed()
      }
    }
  }
  clear() {
    if (!this.pending.size) return
    this.pending.clear()
    this.synth.cancel()
  }
  stop() {
    this.queue = null
    this.clear()
  }
}

export function filterMoments(events,filter) {
  if (filter === "memory") return events.filter(e => e.track === "memory")
  if (filter === "transcript") return events.filter(transcript)
  if (filter === "interruptions") return events.filter(e=>e.interruption)
  if (filter !== "highlights") return events
  const firstPlayback = events.find(e=>e.name === "playback.started" && e.status !== "simulated")
  return events.filter(e=>e.interruption || e === firstPlayback ||
    ["failed","error"].includes(e.status) ||
    ["user.repeated","speech.detected","input_transcript","output_transcript","tool_call"].includes(e.name))
}

function momentTitle(e) {
  if (e.name === "first_reply_audio") return "Model audio arrived"
  if (transcript(e)) return (e.name === "output_transcript" ? "Model · " : "Mic · ") + e.label
  if (e.name !== e.label || !e.name || !/[._]/.test(e.name)) return e.label
  const words = e.name.replace(/[._]/g," ")
  return words.charAt(0).toUpperCase() + words.slice(1)
}

export function playbackEvidence(event) {
  if (event.track !== "playback") return null
  if (event.status === "simulated") return "Simulated playback"
  const position = event.attributes?.position_ms
  const action = {
    "audio.delivered":"Delivery reported",
    "playback.started":"Playback started", "playback.progress":"Playback progress",
    "playback.completed":"Playback completed", "playback.interrupted":"Interrupted",
    "playback.discarded":"Discarded"
  }[event.name] || "Playback event"
  return action + (Number.isFinite(position) && position >= 0 ? " · device position " + timecode(position) : "")
}

export function relationships(selected, events) {
  const others = events.filter(event => event !== selected)
  const links = []
  const match = (label, event) => {
    if (event && !links.some(link => link.event === event)) links.push({label, event})
  }
  const causes = (a,b) => b.cause_id && [a.event_id, a.id, a.request_id].includes(b.cause_id)
  if (selected.parent_span_id) match("Parent", others.find(e => e.span_id === selected.parent_span_id))
  match("Cause", others.find(e => causes(e, selected)))
  for (const event of others) {
    if (selected.span_id && event.parent_span_id === selected.span_id) match("Child", event)
    if (causes(selected,event)) match("Triggered", event)
  }
  return links
}

export function windowSummary(events, a, b) {
  const start = Math.min(a,b)
  const end = Math.max(a,b)
  const requests = new Map()
  let firstPlayback = null
  for (const event of events) {
    if (event.offset_ms > end || event.offset_ms + event.duration_ms < start) continue
    if (event.name === "request" && event.log_id && !event.event_id) {
      requests.set(event.log_id,event.attributes?.cost_usd)
    }
    if (event.name === "playback.started" && event.status !== "simulated" && event.offset_ms >= start) {
      firstPlayback ??= event.offset_ms - start
    }
  }
  let cost = 0, unpriced = 0
  for (const amount of requests.values()) {
    if (amount == null || !Number.isFinite(Number(amount))) unpriced++
    else cost += Number(amount)
  }
  return {start,end,count:requests.size,cost,unpriced,firstPlayback}
}

// Use only unambiguous client acknowledgments. A completed generation or a
// delivered buffer alone says nothing about device playback.
export function deviceClips(events) {
  const sources = new Map()
  const groups = new Map()
  for (const event of events) {
    if (event.name === "audio.output" && event.audio_url && event.request_id) {
      sources.set(event.request_id, sources.has(event.request_id) ? null : event)
    }
    const id = event.attributes?.audio_id
    if (event.status === "simulated" || event.track !== "playback" || !event.name?.startsWith("playback.") ||
        typeof id !== "string" || !id.trim()) continue
    if (!groups.has(id)) groups.set(id,[])
    groups.get(id).push(event)
  }
  const clips = []
  for (const [start,...acks] of groups.values()) {
    if (start.name !== "playback.started") continue
    const source = sources.get(start.request_id)
    const from = start.attributes.position_ms ?? 0
    if (!source || !Number.isSafeInteger(from) || from < 0) continue
    let to = from
    const valid = acks.every((ack,i) => {
      if (ack.request_id && ack.request_id !== start.request_id) return false
      const terminal = ["playback.completed","playback.interrupted"].includes(ack.name)
      if (terminal ? i !== acks.length-1 : ack.name !== "playback.progress") return false
      const next = ack.attributes.position_ms
      if (next == null) return terminal
      if (!Number.isSafeInteger(next) || next < to) return false
      to = next
      return true
    })
    if (!valid) continue
    const duration = Math.min(to,source.duration_ms) - from
    if (duration > 0) clips.push({audio_url:source.audio_url, offset_ms:start.offset_ms,
      duration_ms:duration, source_ms:from, source})
  }
  return clips
}

// One Web Audio clock for every track. Only fetch clips in the playback
// window on demand. A late decode seeks into its clip instead of drifting.
export class TimelineAudio {
  constructor(context, clips, decoded, failed) {
    this.context = context
    this.clips = clips
    this.decoded = decoded
    this.failed = failed
    this.sources = new Set()
    this.scheduled = new Set()
    this.abort = new AbortController()
  }

  async load(event) {
    const response = await fetch(event.audio_url, {signal:this.abort.signal, mode:"same-origin", redirect:"error"})
    if (!response.ok) throw new Error("Audio unavailable")
    return this.context.decodeAudioData(await response.arrayBuffer())
  }

  async prepare(event) {
    this.scheduled.add(event)
    try {
      const buffer = await this.load(event)
      if (!this.abort.signal.aborted) {
        this.decoded(event, buffer)
        return {event, buffer}
      }
    } catch {
      if (!this.abort.signal.aborted) this.failed()
    }
  }

  async start(offset) {
    const initial = this.clips.filter(e => e.offset_ms <= offset + 1500 && e.offset_ms + e.duration_ms > offset)
    const loaded = await Promise.all(initial.map(e => this.prepare(e)))
    if (this.abort.signal.aborted) return false
    this.origin = this.context.currentTime - offset / 1000
    for (const clip of loaded) this.schedule(clip)
    return true
  }

  position() { return (this.context.currentTime - this.origin) * 1000 }

  fill() {
    const now = this.position()
    for (const event of this.clips) {
      if (event.offset_ms > now + 2000) break
      if (event.offset_ms + event.duration_ms <= now || this.scheduled.has(event)) continue
      this.prepare(event).then(clip => this.schedule(clip))
    }
  }

  schedule(clip) {
    if (!clip || this.abort.signal.aborted) return
    const {event, buffer} = clip
    const start = this.origin + event.offset_ms / 1000
    const when = Math.max(this.context.currentTime, start)
    const skip = when - start
    const sample = (event.source_ms || 0) / 1000 + skip
    const remaining = Math.min(buffer.duration - sample, event.duration_ms / 1000 - skip)
    if (remaining <= 0) return
    const source = this.context.createBufferSource()
    source.buffer = buffer
    source.connect(this.context.destination)
    source.onended = () => this.sources.delete(source)
    this.sources.add(source)
    source.start(when,sample,remaining)
  }

  stop() {
    this.abort.abort()
    for (const source of this.sources) source.stop()
    this.sources.clear()
  }
}

function node(tag, classes, text) {
  const el = document.createElement(tag)
  el.className = classes
  if (text != null) el.textContent = text
  return el
}

function icon(name) {
  const el = node("span","ct-icon " + name)
  el.setAttribute("aria-hidden","true")
  return el
}

function button(title, action, glyph = null) {
  const el = node("button","ct-button")
  el.type = "button"
  el.title = title
  el.setAttribute("aria-label",title)
  el.addEventListener("click",action)
  if (glyph) el.append(icon(glyph))
  return el
}

function level(event) {
  const description = [event.name,event.status].join(" ")
  if (/interrupt|cancel|discard|failed|error/i.test(description)) return "interrupted"
  if (event.track === "playback" && /playback\.(progress|completed)/.test(event.name)) return "reported"
  return ""
}

// Preserve a small waveform envelope for zoom and resize, never decoded audio.
function peaks(buffer) {
  const samples = buffer.getChannelData(0)
  const count = Math.min(600,samples.length)
  const result = new Float32Array(count)
  for (let i=0;i<samples.length;i++) {
    const at = Math.floor(i * count / samples.length)
    result[at] = Math.max(result[at],Math.abs(samples[i]))
  }
  return result
}

function drawWave(target, values) {
  if (!values?.length || target.clientWidth < 36) return
  const canvas = node("canvas","ct-wave")
  canvas.width = values.length
  canvas.height = 28
  const pen = canvas.getContext("2d")
  pen.fillStyle = getComputedStyle(target).color
  values.forEach((value,i) => {
    const height = Math.max(1,value * 28)
    pen.fillRect(i,(28-height)/2,1,height)
  })
  target.replaceChildren(canvas)
}

export const ConversationTimeline = {
  mounted() {
    this.position = 0
    this.zoom = 1
    this.muted = new Set()
    this.waveforms = new WeakMap()
    this.reader = new ReplyReader(globalThis.speechSynthesis,globalThis.SpeechSynthesisUtterance,()=>{
      this.reader.stop()
      this.readAloud = false
      this.updateVoice()
      this.voiceHelp.textContent = "Browser speech stopped. Try another local voice or follow the transcript."
    })
    this.voicesChanged = () => this.updateVoice()
    this.reader.synth?.addEventListener?.("voiceschanged",this.voicesChanged)
    this.el.addEventListener("memory:inspect", ({detail}) => {
      const matches = this.events.filter(event => event.event_id === detail.event)
      if (matches.length === 1) {
        this.select(matches[0])
        this.el.scrollIntoView({block:"start"})
      } else {
        this.el.querySelector("[data-memory-warning]")?.remove()
        const warning = node("p","alert alert-warning","This event is missing or ambiguous in the loaded timeline. Refresh and check event IDs.")
        warning.dataset.memoryWarning = ""
        this.el.prepend(warning)
      }
    })
    this.el.classList.add("ct-player")
    this.readTrace()
    this.resize = new ResizeObserver(() => this.layout())
    this.resize.observe(this.el)
    this.hide = () => { if (document.hidden) this.pause() }
    document.addEventListener("visibilitychange", this.hide)
  },

  updated() {
    if (this.raw !== this.el.dataset.trace) this.readTrace()
  },

  readTrace() {
    this.pause()
    this.raw = this.el.dataset.trace
    const trace = traceData(JSON.parse(this.raw))
    this.duration = trace.duration
    this.events = trace.events
    this.attempts = JSON.parse(this.el.dataset.attempts || "{}")
    this.requests = requestIndex(this.events)
    this.voice = voiceTracks(this.events)
    if (!this.voice.missing.length) this.readAloud = false
    this.clips = this.events.filter(e => e.audio_url && e.duration_ms)
    this.device = trace.truncated ? [] : deviceClips(this.events)
    if (!this.device.length) this.deviceMode = false
    const previous = this.events.find(e => e.id === this.selected?.id)
    const interrupts = filterMoments(this.events,"interruptions")
    const highlights = filterMoments(this.events,"highlights")
    const focus = this.filter || this.el.dataset.focus
    this.filter = focus === "memory" && filterMoments(this.events,"memory").length ? "memory" :
      focus === "transcript" && this.voice.captions.length ? "transcript" :
      focus === "interruptions" && interrupts.length ? "interruptions" :
      focus === "highlights" && highlights.length ? "highlights" : "all"
    const requested = !previous && this.requests.get(this.el.dataset.requestId || new URLSearchParams(window.location.search).get("request_id"))
    if (requested) this.filter = "all"
    this.selected = previous || requested || filterMoments(this.events,this.filter)[0]
    if (!previous && this.selected) this.position = this.selected.offset_ms
    this.position = Math.min(this.position,this.duration)
    this.el.replaceChildren()
    this.rows = []
    if (!this.events.length) {
      this.blocks?.clear()
      this.el.append(node("p","ct-note","Waiting for the first event."))
      return
    }
    this.muteButtons = []
    this.transport()
    this.voiceBar()
    this.viewport = node("div","ct-viewport")
    this.paper = node("div","ct-paper")
    this.ruler = node("div","ct-ruler")
    this.ruler.title = "Click to seek or drag to inspect an interval"
    this.ruler.onpointerdown = e => {
      if (!e.isPrimary || e.button !== 0) return
      this.pause()
      this.ruler.setPointerCapture(e.pointerId)
      this.drag = {id:e.pointerId, x:e.clientX, start:this.atPointer(e)}
    }
    this.ruler.onpointermove = e => {
      if (this.drag?.id === e.pointerId) this.highlight(this.drag.start,this.atPointer(e))
    }
    this.ruler.onpointerup = e => {
      if (this.drag?.id !== e.pointerId) return
      const end = this.atPointer(e)
      if (Math.abs(e.clientX-this.drag.x) < 4) {
        this.clearWindow()
        this.seek(end)
      } else {
        this.showWindow(this.drag.start,end)
        this.seek(Math.min(this.drag.start,end))
      }
      this.drag = null
    }
    this.ruler.onpointercancel = () => this.clearWindow()
    const header = node("div","ct-track")
    header.append(node("span","ct-heading","Tracks"),this.ruler)
    this.paper.append(header)
    this.viewport.append(this.paper)
    this.el.append(this.viewport)
    for (const [key,[name,glyph]] of tracks) {
      const events = this.events.filter(event => event.track === key)
      if (!events.length) continue
      const row = node("div","ct-track ct-" + key)
      const title = node("div","ct-heading")
      title.append(icon(glyph),node("span","",name))
      if (events.some(e=>e.audio_url)) {
        const mute = button("Mute " + name, () => {
          if (this.muted.has(key)) this.muted.delete(key)
          else this.muted.add(key)
          refresh()
          this.updateMonitor()
          if (this.playing) this.play()
        })
        const refresh = () => {
          const off = this.muted.has(key)
          mute.replaceChildren(icon(off ? "hero-speaker-x-mark" : "hero-speaker-wave"))
          mute.title = (off ? "Unmute " : "Mute ") + name
          mute.setAttribute("aria-label",mute.title)
        }
        refresh()
        this.muteButtons.push(mute)
        title.append(mute)
      }
      const lane = node("div","ct-lane")
      lane.onclick = e => {
        if (e.target.closest("button")) return
        const at = this.atPointer(e)
        this.seek(at)
        const before = events.filter(event => event.offset_ms <= at)
        const from = before.reduce((end,event) => Math.max(end,event.offset_ms+event.duration_ms),0)
        const until = events[before.length]?.offset_ms ?? this.duration
        if (from <= at && until > from) this.showWindow(from,until,name)
      }
      row.append(title,lane)
      this.paper.append(row)
      this.rows.push({lane,events})
    }
    this.needle = node("div","ct-needle")
    this.band = node("div","ct-band")
    this.paper.append(this.band,this.needle)
    this.summary = node("div","ct-summary")
    this.clearWindow()
    this.inspector = node("div","ct-details")
    this.note = node("div","ct-note")
    this.monitor = button("Device reconstruction", () => {
      this.deviceMode = !this.deviceMode
      this.updateMonitor()
      if (this.playing) this.play()
    })
    this.monitor.classList.add("ct-monitor")
    this.monitor.hidden = !this.device.length
    this.notice = node("span","ct-notice")
    this.notice.setAttribute("role","status")
    this.note.append(this.monitor,this.notice,node("span","ct-help","Drag on the ruler or click a gap to inspect an interval."))
    this.updateMonitor()
    const inspect = node("div","ct-explore")
    const browser = node("div","ct-browser")
    const tabs = node("div","ct-filters")
    this.list = node("div","ct-moments")
    this.filters = new Map()
    for (const [key,label,items] of [["all","All",this.events],["transcript","Transcript",this.voice.captions],["memory","Memory",filterMoments(this.events,"memory")],["highlights","Highlights",highlights],["interruptions","Interruptions",interrupts]]) {
      if (!items.length) continue
      const tab = button(label + " · " + items.length, () => {
        this.filter = key
        this.renderMoments()
        const selection = items.includes(this.selected) ? this.selected : items[0]
        this.select(selection)
      })
      tab.textContent = label
      tab.append(node("span","",items.length))
      this.filters.set(key,tab)
      tabs.append(tab)
    }
    browser.append(tabs,this.list)
    inspect.append(browser,this.inspector)
    this.el.append(this.summary,this.note,inspect)
    this.renderMoments()
    this.layout()
    this.inspect()
  },

  renderMoments() {
    for (const [key,tab] of this.filters) tab.setAttribute("aria-pressed",String(key === this.filter))
    this.moments = new Map()
    const fragment = document.createDocumentFragment()
    for (const e of filterMoments(this.events,this.filter)) {
      const stamp = timecode(e.offset_ms)
      const title = momentTitle(e)
      const row = button(stamp + " · " + title,()=>this.select(e))
      row.className = "ct-moment ct-" + e.track + (e.interruption ? " ct-stop" : "")
      row.append(node("time","",stamp),icon(tracks.get(e.track)[1]),node("span","ct-caption",title))
      this.moments.set(e,row)
      fragment.append(row)
    }
    this.list.replaceChildren(fragment)
  },

  voiceBar() {
    const {summary,missing,replies,captions} = this.voice
    this.voicePanel = null
    if (!summary && !captions.length) return
    const panel = node("div","ct-voice")
    this.voicePanel = panel
    const bar = node("div","ct-voice-bar")
    bar.append(node("strong","",summary || "Transcript"))
    this.readButton = button("Read missing replies",()=>{
      this.readAloud = !this.readAloud
      this.updateMonitor()
      if (this.playing) this.play()
    })
    this.readButton.classList.add("ct-read")
    this.readButton.hidden = !missing.length
    this.jump = button("Next reply",()=>{
      const reply = replies.find(e=>e.offset_ms > this.position + 1) || replies[0]
      if (!reply) return
      this.select(reply)
      this.play()
    })
    this.jump.textContent = "Next reply"
    this.jump.append(icon("hero-forward"))
    this.jump.hidden = !replies.length
    bar.append(this.readButton,this.jump)
    this.voiceHelp = node("span","ct-voice-help")
    if (missing.length) {
      const hint = node("div","ct-voice-hint")
      hint.append(this.voiceHelp)
      if (this.events.some(e=>e.attributes?.provider==="google" && e.attributes?.call_type==="realtime")) {
        const link = node("a","","Record both sides next time")
        link.href = "https://www.dodorouter.com/docs/api/gemini-live/#save-audio-for-playback"
        hint.append(link)
      }
      panel.append(bar,hint)
    } else panel.append(bar)
    this.subtitle = node("div","ct-subtitle")
    this.subtitle.hidden = !captions.length
    this.caption = undefined
    panel.append(this.subtitle)
    this.el.append(panel)
    this.updateVoice()
  },

  updateVoice() {
    if (!this.voicePanel) return
    this.voicePanel.hidden = Boolean(this.deviceMode)
    if (!this.voice.missing.length) return
    const available = this.reader.available()
    if (!available) this.readAloud = false
    const muted = this.muted.has("model")
    this.readButton.disabled = !available || muted
    this.readButton.setAttribute("aria-pressed",String(Boolean(this.readAloud)))
    this.readButton.replaceChildren(icon(this.readAloud ? "hero-speaker-wave" : "hero-speaker-x-mark"),"Read missing replies")
    this.voiceHelp.textContent = muted ? "Model muted." : !available ?
      "No local browser voice available. Follow the transcript during playback." :
      this.readAloud ? "Synthetic browser voice on · wording follows the transcript. Timing is approximate." :
      "Turn on a synthetic browser voice to hear unrecorded replies."
  },

  paintCaption() {
    if (!this.voicePanel || this.subtitle.hidden || this.deviceMode) return
    const cue = this.voice.captions.findLast(e=>e.offset_ms <= this.position) || null
    if (cue === this.caption) return
    this.caption = cue
    if (!cue) {
      this.subtitle.replaceChildren(node("span","ct-upcoming","Transcript starts at " + timecode(this.voice.captions[0].offset_ms)))
      return
    }
    const model = cue.name === "output_transcript"
    const speaker = node("strong",model ? "ct-model" : "ct-microphone",model ? "Model" : "Mic")
    this.subtitle.replaceChildren(speaker,node("span","",cue.label))
    this.subtitle.scrollTop = 0
  },

  updateMonitor() {
    this.updateVoice()
    const enabled = Boolean(this.deviceMode)
    this.monitor.setAttribute("aria-pressed",String(enabled))
    this.monitor.replaceChildren(icon(enabled ? "hero-check-circle-solid" : "hero-speaker-wave"),"Device reconstruction")
    for (const button of this.muteButtons) button.hidden = enabled
    if (enabled) {
      this.notice.textContent = this.device.length
        ? "Device mix · acknowledged portions only, estimated at normal speed."
        : "Silent · no unambiguous playback segments linked to saved output in a complete trace."
    } else {
      this.notice.textContent = this.readAloud && !this.muted.has("model")
        ? "Synthetic replies are excluded from device reconstruction."
        : this.clips.length
        ? "Saved recordings · device playback may differ."
        : "No saved recordings."
    }
  },

  transport() {
    const controls = node("div","ct-controls")
    this.toggle = button("Play", () => this.playing ? this.pause() : this.play(),"hero-play-solid")
    this.toggle.classList.add("ct-play")
    this.toggle.disabled = !this.duration
    const restart = button("Return to start", () => this.seek(0),"hero-backward")
    this.clock = node("span","ct-clock")
    this.scrubber = node("input","ct-scrubber")
    this.scrubber.type = "range"
    this.scrubber.min = 0
    this.scrubber.max = this.duration
    this.scrubber.step = 1
    this.scrubber.disabled = !this.duration
    this.scrubber.setAttribute("aria-label","Timeline position")
    this.scrubber.oninput = () => {
      this.resume ||= this.playing
      this.pause()
      this.position = Number(this.scrubber.value)
      this.paint()
    }
    this.scrubber.onchange = () => {
      if (this.resume) this.play()
      this.resume = false
    }
    this.zoomOut = button("Zoom out", () => this.setZoom(this.zoom/2),"hero-minus")
    this.zoomIn = button("Zoom in", () => this.setZoom(this.zoom*2),"hero-plus")
    controls.append(this.toggle,restart,this.clock,this.scrubber,
      node("span","ct-duration",timecode(this.duration)),this.zoomOut,this.zoomIn)
    if (this.el.dataset.fork === "enabled") {
      const fork = button("Fork here", () => {
        this.pause()
        this.pushEvent("fork_here", {ms: Math.floor(this.position)}, () => {
          const panel = document.getElementById("fork-panel")
          if (!panel) return
          panel.open = true
          const first = panel.querySelector("input[type=checkbox]:checked")
          if (first) first.scrollIntoView({block:"nearest"})
          panel.scrollIntoView({block: "center", behavior: "smooth"})
        })
      })
      fork.textContent = "Fork here"
      fork.className = "btn btn-sm btn-outline"
      controls.append(fork)
    }
    this.el.append(controls)
  },

  setZoom(zoom) {
    this.zoom = clamp(zoom,1,32)
    this.layout()
  },

  layout() {
    if (!this.rows.length) return
    this.zoomOut.disabled = this.zoom === 1
    this.zoomIn.disabled = this.zoom === 32
    this.paper.style.width = this.zoom * 100 + "%"
    const width = this.ruler.clientWidth
    if (!width) return
    const {ticks, pixels} = rulerTicks(this.duration,width)
    this.paper.style.setProperty("--ct-step", pixels + "px")
    this.ruler.replaceChildren(...ticks.map(({text,x}) => {
      const tick = node("span",x === 0 ? "ct-first" : x === width ? "ct-last" : "",text)
      tick.style.left = x + "px"
      return tick
    }))
    this.blocks = new Map()
    for (const {lane,events} of this.rows) {
      const nodes = document.createDocumentFragment()
      let height = 0
      for (const {event,x,width:span,row,point,room} of slots(events,this.duration,width)) {
        height = Math.max(height, row * 31 + 44)
        const text = timecode(event.offset_ms) + " · " + event.label
        const block = button(text, () => this.select(event))
        block.className = "ct-event " + (point ? "ct-point " : "") + level(event)
        block.style.left = x + "px"
        block.style.top = (row * 31 + 8) + "px"
        block.style.width = (point ? Math.min(180,room) : span) + "px"
        block.setAttribute("aria-pressed", String(event === this.selected))
        block.append(node("span","ct-caption",momentTitle(event)))
        this.blocks.set(event, block)
        nodes.append(block)
      }
      lane.replaceChildren(nodes)
      lane.style.height = height + "px"
    }
    for (const clip of this.clips) drawWave(this.blocks.get(clip),this.waveforms.get(clip))
    this.paint()
  },

  atPointer(e) {
    const rect = e.currentTarget.getBoundingClientRect()
    return Math.round(clamp((e.clientX-rect.left)/rect.width,0,1) * this.duration)
  },

  highlight(a,b) {
    this.band.hidden = false
    const scale = Math.max(1,this.duration)
    this.band.style.setProperty("--ct-from", Math.min(a,b)/scale)
    this.band.style.setProperty("--ct-size", Math.abs(a-b)/scale)
  },

  clearWindow() {
    this.band.hidden = this.summary.hidden = true
    this.drag = null
  },

  showWindow(a,b,gap) {
    const {start,end,count,cost,unpriced,firstPlayback} = windowSummary(this.events,a,b)
    this.highlight(start,end)
    this.summary.hidden = false
    const spans = [(gap ? gap + " event gap · " : "") + timecode(end-start),
      timecode(start) + " – " + timecode(end),
      count + " overlapping request" + (count === 1 ? "" : "s")]
    if (count > unpriced) spans.push("$" + Number(cost.toPrecision(4)) + " full request cost")
    if (unpriced) spans.push(unpriced + " unpriced")
    spans.push(firstPlayback == null ? "No playback start recorded" : "First playback start +" + timecode(firstPlayback))
    this.summary.replaceChildren(...spans.map(text=>node("span","",text)),
      button("Clear interval",()=>this.clearWindow(),"hero-x-mark"))
  },

  seek(position) {
    this.position = position
    this.paint()
    if (this.playing) this.play()
  },

  select(event) {
    this.pause()
    this.clearWindow()
    this.blocks.get(this.selected)?.setAttribute("aria-pressed","false")
    this.moments.get(this.selected)?.setAttribute("aria-pressed","false")
    if (!this.moments.has(event)) {
      this.filter = "all"
      this.renderMoments()
    }
    this.selected = event
    const block = this.blocks.get(event)
    block.setAttribute("aria-pressed","true")
    const lane = block.parentElement
    if (block.offsetTop < lane.scrollTop || block.offsetTop + block.offsetHeight > lane.scrollTop + lane.clientHeight) {
      lane.scrollTop = block.offsetTop - 8
    }
    this.seek(event.offset_ms)
    this.inspect()
  },

  inspect() {
    const event = this.selected
    const row = this.moments.get(event)
    if (row) {
      row.setAttribute("aria-pressed","true")
      if (row.offsetTop < this.list.scrollTop || row.offsetTop + row.offsetHeight > this.list.scrollTop + this.list.clientHeight) {
        this.list.scrollTop = row.offsetTop - this.list.clientHeight/2 + row.offsetHeight/2
      }
    }
    const items = Array.from(this.moments.keys())
    const index = items.indexOf(event)
    const previous = button("Previous event", () => this.select(items[index-1]),"hero-chevron-left")
    const next = button("Next event", () => this.select(items[index+1]),"hero-chevron-right")
    previous.disabled = index === 0
    next.disabled = index === items.length-1
    const heading = node("div","ct-line")
    heading.append(previous, node("span","ct-count", (index+1) + " / " + items.length), next,
      node("span","ct-stamp",timecode(event.offset_ms)),node("strong","ct-title",momentTitle(event)))
    const request = this.requests.get(event.log_id)
    if (event.log_id) {
      const link = node("a","ct-link","Open request")
      link.href = requestPath(event.log_id, request?.status, window.location)
      link.append(icon("hero-arrow-up-right"))
      heading.append(link)
    }
    this.inspector.replaceChildren(heading)
    const evidence = playbackEvidence(event)
    const info = [tracks.get(event.track)[0],!request && event.router,event.name !== event.label && event.name,
      evidence || (event !== request && event.status),event !== request && event.duration_ms && timecode(event.duration_ms) + " duration",
      event.audio_url && event.attributes?.timing === "approximate" && "Approximate audio timing"].filter(Boolean)
    this.inspector.append(node("p","ct-info",info.join(" · ")))
    if (transcript(event)) {
      const actions = node("div","ct-relations")
      for (const field of ["history",event.name === "input_transcript" ? "question" : "answer"]) {
        const add = button("Add to " + field, () => {
          const target = document.getElementById("judge_" + field)
          if (!target) {
            actions.querySelector("small")?.remove()
            actions.append(node("small","","Open the memory review form first."))
            return
          }
          target.value = [target.value, event.label].filter(Boolean).join("\n")
          target.dispatchEvent(new Event("input",{bubbles:true}))
          target.focus()
        })
        add.textContent = add.title
        actions.append(add)
      }
      this.inspector.append(actions)
    }
    const attrs = event.attributes || {}
    const facts = [
      ["Connection",attrs.connection],["Restoration",attrs.restoration],["Transcript access",attrs.eligibility],
      ["Measurement",attrs.measurement],["Revision",attrs.revision_id],
      ["Reason", attrs.reason], ["Generated", Number.isFinite(attrs.generated_words) ? attrs.generated_words + " words" : null],
      ["Delivered", Number.isFinite(attrs.delivered_words) ? attrs.delivered_words + " words" : null],
      ["Discarded",Number.isFinite(attrs.discarded_words) ? attrs.discarded_words + " words" : null],
      ["X posts fetched", Number.isFinite(attrs.x_posts_fetched) ? String(attrs.x_posts_fetched) : null],
      ["X users fetched", Number.isFinite(attrs.x_users_fetched) ? String(attrs.x_users_fetched) : null],
      ["Sources", Array.isArray(attrs.citations) && attrs.citations.length ? String(attrs.citations.length) : null]
    ].filter(([,v])=>typeof v === "string" && v.length)
    const metrics = request ? requestFacts(request,this.attempts[event.log_id]) : [
      ["First audio", Number.isFinite(attrs.first_audio_ms) ? attrs.first_audio_ms + " ms" : null],
      ["First byte", Number.isFinite(attrs.ttfb_ms) ? attrs.ttfb_ms + " ms" : null],
      ["Cost", Number.isFinite(attrs.cost_usd) ? "$" + Number(attrs.cost_usd.toPrecision(4)) : null]
    ].filter(([,v])=>typeof v === "string" && v.length)
    const groups = request ? [[facts,"Event"],[metrics,"Request"]] : [[[...facts,...metrics],"Event"]]
    for (const [fields,group] of groups) {
      if (!fields.length) continue
      if (group === "Request" && event !== request) {
        this.inspector.append(node("p","ct-request-heading","Related request"))
      }
      const box = node("dl","ct-facts")
      box.setAttribute("aria-label",group + " details")
      for (const [key,value] of fields) {
        const item = node("div","")
        item.append(node("dt","",key),node("dd","",value))
        box.append(item)
      }
      this.inspector.append(box)
    }
    const links = relationships(event,this.events)
    if (links.length) {
      const relations = node("div","ct-relations")
      for (const {label,event:related} of links) {
        const jump = button(label + " · " + related.label, () => this.select(related))
        jump.textContent = jump.title
        relations.append(jump)
      }
      this.inspector.append(relations)
    }
    const details = node("details","ct-data")
    details.append(node("summary","","Event data"))
    const {audio_url,...metadata} = event
    details.append(node("pre","",JSON.stringify(metadata,null,2)))
    this.inspector.append(details)
  },

  paint() {
    const ratio = this.duration ? this.position/this.duration : 0
    this.paintCaption()
    this.clock.textContent = timecode(this.position)
    this.scrubber.value = this.position
    this.scrubber.setAttribute("aria-valuetext",this.clock.textContent)
    this.needle.style.setProperty("--ct-position", ratio)
    if (this.viewport.scrollWidth > this.viewport.clientWidth) {
      const point = ratio * this.ruler.clientWidth
      const available = this.viewport.clientWidth - this.ruler.offsetLeft
      const distance = point - this.viewport.scrollLeft
      if (distance < 0 || distance > available) this.viewport.scrollLeft = point - available/5
    }
  },

  async play() {
    this.pause()
    if (this.position >= this.duration) this.position = 0
    const run = {}
    this.playing = run
    this.toggle.replaceChildren(icon("hero-pause-solid"))
    this.toggle.title = "Pause"
    this.toggle.setAttribute("aria-label","Pause")
    const mix = this.deviceMode ? this.device : this.clips.filter(e => !this.muted.has(e.track))
    const clips = mix.filter(e => e.offset_ms+e.duration_ms > this.position)
    if (clips.length) {
      const fail = () => { this.notice.textContent = "Some source audio is unavailable. Event timing remains visible." }
      try {
        this.context ||= new AudioContext()
        await this.context.resume()
        if (this.playing !== run) return
        this.audio = new TimelineAudio(this.context,clips,(clip,buffer) => {
          const event = clip.source || clip
          const values = this.waveforms.get(event) || peaks(buffer)
          this.waveforms.set(event,values)
          drawWave(this.blocks.get(event),values)
        },fail)
        if (!await this.audio.start(this.position)) return
      } catch {
        if (this.playing !== run) return
        this.audio?.stop()
        this.audio = null
        fail()
      }
    }
    if (this.playing !== run) return
    if (this.readAloud && !this.deviceMode && !this.muted.has("model")) this.reader.start(this.voice.cues,this.position)
    const origin = performance.now() - this.position
    const tick = () => {
      if (this.playing !== run) return
      this.position = clamp(this.audio?.position() ?? performance.now() - origin,0,this.duration)
      this.paint()
      if (this.position >= this.duration) return this.pause()
      this.reader.tick(this.position)
      this.audio?.fill()
      this.frame = requestAnimationFrame(tick)
    }
    tick()
  },

  pause() {
    if (!this.playing) return
    this.reader.stop()
    this.playing = null
    this.audio?.stop()
    this.audio = null
    cancelAnimationFrame(this.frame)
    this.toggle.replaceChildren(icon("hero-play-solid"))
    this.toggle.title = "Play"
    this.toggle.setAttribute("aria-label","Play")
  },

  disconnected() { this.pause() },

  destroyed() {
    this.pause()
    this.reader.synth?.removeEventListener?.("voiceschanged",this.voicesChanged)
    this.context?.close()
    this.resize.disconnect()
    document.removeEventListener("visibilitychange", this.hide)
  }
}
