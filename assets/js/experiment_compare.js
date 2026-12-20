import {traceData, timecode, deviceClips, TimelineAudio, rulerTicks} from "./conversation_timeline.js"
import {experienceMetrics, evaluatePolicies} from "../../sdk/dodo.mjs"
import {exampleTrace, experiment, walkbot} from "../../sdk/examples/walkbot-policy.mjs"

const names = ["A · Original", "B · Candidate"]
const metrics = [
  ["first_playback_ms", "First playback"], ["longest_silence_ms", "Longest silence"],
  ["interruptions", "Interruptions"], ["discarded", "Discards"],
  ["repeated_requests", "Repeated requests"], ["discarded_words", "Discarded words"],
  ["cost_usd", "Cost"]
]

function validTime(n) { return Number.isSafeInteger(n) && n >= 0 && n <= 86400000 }

// Only the dashboard may supply recordings from different sessions and
// authenticated clip URLs. File imports always go through pair() below.
export function recordedPair(original,candidate) {
  const sides = [traceData(original),traceData(candidate)]
  return {sides, duration: Math.max(...sides.map(s => s.duration)), fork: 0}
}

export function pair(original, candidate) {
  const sides = [original,candidate].map(trace => {
    if (!trace || !Array.isArray(trace.events) || trace.events.length > 10000 ||
        !validTime(trace.duration_ms ?? 0) || !validTime(trace.fork_at_ms ?? 0) ||
        trace.truncated || trace.next_offset != null || trace.events.some(event =>
          typeof event?.name !== "string" || !validTime(event.offset_ms) ||
          !validTime(event.duration_ms ?? 0))) {
      throw new Error("Choose complete traces with millisecond timestamps and up to 10,000 events per side.")
    }
    const side = traceData(trace)
    for (const e of side.events) {
      e.audio_url = null
      if (typeof e.label !== "string") e.label = e.name
    }
    return side
  })
  if (!original.session_id || typeof original.session_id !== "string" ||
      original.session_id !== candidate.session_id) throw new Error("Both traces must have the same session ID.")
  return {sides, duration: Math.max(...sides.map(s => s.duration)), fork: candidate.fork_at_ms ?? 0}
}

export function tracks(sides, files, device) {
  const selected = new Map(files.map(file => [file.name,file]))
  if (selected.size !== files.length) throw new Error("Duplicate WAV filenames. Give each recording a unique name.")
  return sides.flatMap(({events},side) => {
    const source = events.map(e => {
      const filename = e.audio_file || (typeof e.log_id === "string" && e.log_id + "-" + e.name.split(".")[1] + ".wav")
      const file = selected.get(filename)
      return file && ["audio.input","audio.output"].includes(e.name)
        ? {...e, audio_url: file.name} : e
    })
    const clips = device ? deviceClips(source) : source.filter(e => e.audio_url && e.duration_ms > 0)
    return clips.map(e => ({...e, file:selected.get(e.audio_url), side}))
  }).sort((a,b) => a.offset_ms - b.offset_ms)
}

export function differences(sides, fork = 0) {
  const results = sides.map(s => experienceMetrics(s.events.filter(e => e.offset_ms >= fork), fork))
  return metrics.map(([key,label]) => {
    const [a,b] = results.map(result => Number.isFinite(result[key]) ? result[key] : null)
    return {key,label, values:[a,b,a == null || b == null ? null : b-a]}
  })
}

// TimelineAudio supplies the same origin and scheduling window to both gain buses.
// Switching A/B changes only gain, so even an ongoing utterance stays aligned.
export class CompareAudio extends TimelineAudio {
  constructor(ctx, clips, selected, failed) {
    const buses = names.map(() => {
      const gain = ctx.createGain()
      gain.connect(ctx.destination)
      return gain
    })
    super({
      get currentTime() { return ctx.currentTime },
      createBufferSource: () => ctx.createBufferSource(),
      decodeAudioData: data => ctx.decodeAudioData(data)
    },clips,()=>{},failed)
    this.ctx = ctx
    this.buses = buses
    this.select(selected)
  }
  select(selected) {
    this.buses.forEach((bus,i) => bus.gain.value = Number(i === selected))
  }
  async load(event) {
    if (event.file) return this.ctx.decodeAudioData(await event.file.arrayBuffer())
    return super.load(event)
  }
  schedule(clip) {
    if (clip) this.context.destination = this.buses[clip.event.side]
    super.schedule(clip)
  }
  stop() {
    super.stop()
    this.buses.forEach(bus => bus.disconnect())
  }
}

function show(key, n, delta) {
  if (n == null) return "—"
  const v = Math.abs(n)
  const amount = key.endsWith("_ms") ? Number((v / 1000).toFixed(3)) + " s" :
    key === "cost_usd" ? "$" + Number(v.toFixed(6)) : v
  return (n < 0 ? "−" : delta && n > 0 ? "+" : "") + amount
}

export function playbackSummary(sides, fork = 0) {
  const starts = sides.map(side => side.events.find(e =>
    e.offset_ms >= fork && e.name === "playback.started")?.offset_ms ?? null)
  const [a,b] = starts
  let title
  if (a == null && b == null) title = "No playback starts reported"
  else if (a == null || b == null) title = "No playback start reported for " + (a == null ? "A" : "B")
  else if (a === b) title = "Playback starts at the same time"
  else title = "Playback starts " + show("first_playback_ms", Math.abs(b-a)) + (b<a ? " earlier" : " later")
  return {title, starts}
}

const isWarning = e => /interrupt|cancel|discard|error/.test(e.name)
export function moments(events, scale) {
  const groups = new Map()
  for (const e of events) {
    const key = Math.floor(e.offset_ms * scale / 28)
    if (!groups.has(key)) groups.set(key,[])
    groups.get(key).push(e)
  }
  return Array.from(groups.values(), group => {
    const warning = group.find(isWarning)
    const highlight = warning || group.find(e=>e.name==="playback.started") ||
      group.find(e=>e.name==="audio.output") || group[0]
    return {highlight,warning:!!warning,events:group}
  })
}

const labels = new Map([
  ["playback.started","Playback starts"],["playback.completed","Playback ends"],
  ["playback.interrupted","Interrupted"],["playback.discarded","Discarded"],
  ["story.requested","Story requested"],["story.generation.cancelled","Story cancelled"],
  ["story.sentence.ready","Sentence ready"],["speech.detected","Speech detected"],
  ["audio.input","Microphone"],["audio.output","Generated audio"]
])
const caption = event => labels.get(event.name) || event.label

function el(tag, text, style = "") {
  const node = document.createElement(tag)
  node.textContent = text
  node.className = style
  return node
}

export async function readPair(files) {
  const json = files.filter(f => /\.json$/i.test(f.name))
  const wav = files.filter(f => /\.wav$/i.test(f.name))
  if (json.length < 1 || json.length > 2 || json.some(f => f.size > 16 * 1024 * 1024) ||
      wav.reduce((n,f) => n + f.size,0) > 128 * 1024 * 1024) {
    throw new Error("Choose one bundle or two JSON files up to 16 MiB each and up to 128 MiB of WAVs.")
  }
  const traces = await Promise.all(json.map(async file => JSON.parse(await file.text())))
  if (traces.length === 2 && traces[0]?.fork_at_ms != null && traces[1]?.fork_at_ms == null) traces.reverse()
  const [original,candidate] = traces.length === 2 ? traces : [traces[0]?.original,traces[0]?.candidate]
  return {original,candidate,wav}
}

export async function walkbotBatch(files) {
  if (!files.length || files.length > 100 || files.reduce((sum,f)=>sum+f.size,0)>32*1024*1024) {
    throw new Error("Select 1–100 traces up to 32 MiB in total.")
  }
  const traces = await Promise.all(files.map(async file => JSON.parse(await file.text())))
  if (new Set(traces.map(t=>t.session_id)).size !== traces.length) throw new Error("Choose distinct sessions.")
  for (const trace of traces) {
    pair(trace,trace)
    if (!trace.events.some(e=>e.name==="story.requested")) throw new Error("Each trace needs story.requested.")
  }
  return evaluatePolicies(traces,[true,false].map(cancelOnSpeech=>({
    name:cancelOnSpeech ? "Cancel on speech" : "Keep writing",
    application:walkbot,
    isInput:e=>["story.requested","speech.detected"].includes(e.name),
    overrides:{writerMs:2800,synthesisMs:500,cancelOnSpeech}
  })))
}

// Retain the comparison and cursor, but never play hidden audio.
export function observePlayer(root, stop, render, Resize = ResizeObserver) {
  const doc = root.ownerDocument
  const hide = () => { if (doc.hidden) stop() }
  let lastWidth = 0
  const observer = new Resize(([{contentRect:{width}}]) => {
    if (width === lastWidth) return
    lastWidth = width
    if (width > 0) render(width)
    else stop()
  })
  observer.observe(root)
  doc.addEventListener("visibilitychange",hide)
  return () => {
    observer.disconnect()
    doc.removeEventListener("visibilitychange",hide)
  }
}

export async function demoPair(params) {
  const delay = (key, upper, fallback) => {
    const value = Number(params.get(key))
    return value >= 100 && value <= upper && value % 100 === 0 ? value : fallback
  }
  const timing = {writerMs:delay("writer",6000,2800), synthesisMs:delay("synthesis",2000,500)}
  const [original,candidate] = await Promise.all([true,false].map(cancel=>experiment(exampleTrace,cancel,timing)))
  return {original,candidate,wav:[]}
}

export default {
  mounted() {
    const recordings = this.el.dataset.recordings
    const find = selector => this.el.querySelector(selector)
    const play = find("[data-play]"), slider = find("#compare-position")
    const files = find("#compare-files"), mode = find("#compare-mode")
    const buttons = [...this.el.querySelectorAll("[data-side]")]
    let state, clips, audio, context, raf, selected = 0, revision = 0
    let position = 0, inspect
    const back = find("[data-back]"), next = find("[data-next]")
    const playback = playing => {
      play.setAttribute("aria-label", playing ? "Pause" : "Play")
      play.title = playing ? "Pause" : "Play"
    }
    const stop = () => {
      cancelAnimationFrame(raf)
      audio?.stop()
      audio = null
      playback(false)
    }
    const error = message => { find("[data-error]").textContent = message }
    const detail = (index, group, focus) => {
      const box = inspect[index].box
      const e = focus || group[0]
      if (e === box.current && box.textContent && !focus) return
      box.current = focus ? null : e
      box.replaceChildren(el("div",names[index] + (e ? " · " + timecode(e.offset_ms) : ""), "ec-title"))
      if (!e) {
        box.append(el("span","Waiting for first event","ec-caption"))
        return
      }
      for (const event of group) {
        const entry = el("details","")
        const summary = el("summary",(group.length>1 ? timecode(event.offset_ms)+" · " : "") + caption(event))
        const evidence = [event.track,event.evidence,event.status,event.router].filter(x=>typeof x==="string")
        summary.append(el("span",evidence.join(" · "),"ec-meta"))
        entry.append(summary)
        entry.ontoggle = () => {
          if (entry.open && !entry.querySelector("pre")) entry.append(el("pre",JSON.stringify(event,null,2)))
        }
        box.append(entry)
      }
      box.scrollTop = 0
    }
    const seek = at => {
      position = Math.min(state.duration,Math.max(0,Math.round(at)))
      slider.value = position
      slider.setAttribute("aria-valuetext",timecode(position))
      find("[data-clock]").textContent = timecode(position) + " / " + timecode(state.duration)
      this.el.style.setProperty("--ec-marker", 100 * position / Math.max(state.duration,1) + "%")
      back.disabled = !position
      next.disabled = position >= state.duration
      inspect.forEach(({events},side) => {
        const e = events.findLast(e => e.offset_ms <= position)
        detail(side,e ? [e] : [])
      })
    }
    back.onclick = () => { stop(); seek(state.points.findLast(at=>at<position) ?? 0) }
    next.onclick = () => { stop(); seek(state.points.find(at=>at>position) ?? state.duration) }
    const render = () => {
      if (!state || !this.el.clientWidth) return
      const rows = find("[data-rows]")
      rows.replaceChildren()
      const width = Math.max(100,rows.clientWidth)
      const ruler = el("div","","ec-ruler")
      const {ticks,pixels} = rulerTicks(state.duration,width)
      rows.style.setProperty("--ec-unit",pixels+"px")
      for (const {text,x} of ticks) {
        if (x && width - x < 58) continue
        const tick = el("span",text)
        tick.style.left = x + "px"
        ruler.append(tick)
      }
      rows.append(ruler)
      state.sides.forEach(({events},i) => {
        const title = el("div",names[i],"ec-title")
        title.append(el("span",events.length+" "+(events.length===1?"event":"events"),"ec-count"))
        const at = state.summary.starts[i]
        if (at != null) {
          const jump = el("button","First playback · "+show("first_playback_ms",at),"ec-jump")
          jump.type = "button"
          jump.onclick = () => { stop(); seek(at) }
          title.append(jump)
        }
        rows.append(title)
        const track = el("div","","ec-track")
        const lanes = []
        const scale = width / Math.max(1,state.duration)
        // Group nearby events for legibility. Clicking a group exposes its full contents.
        for (const {events:group,highlight,warning} of moments(events,scale)) {
          const title = caption(highlight) + (group.length > 1 ? " +" + (group.length - 1) : "")
          const anchor = highlight.offset_ms * scale
          const span = Math.min(width,Math.max(32, highlight.duration_ms * scale, Math.min(162,title.length * 6.35 + 22)))
          const x = anchor + span <= width ? anchor : Math.max(0,anchor - span)
          let lane = lanes.findIndex(end => end + 3 <= x)
          if (lane < 0) lane = lanes.length
          lanes[lane] = x + span
          const pin = el("button",title,"ec-event")
          pin.type = "button"
          pin.title = group.slice(0,10).map(e => timecode(e.offset_ms) + " · " + e.label).join("\n")
          pin.setAttribute("aria-label",pin.title)
          pin.style.setProperty("--at",Math.max(0,Math.min(anchor - x,span - 3)) + "px")
          pin.classList.toggle("ec-warning",warning)
          Object.assign(pin.style,{left:x+"px",top:(6+lane*28)+"px",width:span+"px"})
          pin.onclick = event => {
            event.stopPropagation()
            stop()
            seek(highlight.offset_ms)
            detail(i,group,highlight)
          }
          track.append(pin)
        }
        track.style.height = Math.max(1,lanes.length)*28 + 8 + "px"
        track.onclick = e => { stop(); seek(e.offsetX / width * state.duration) }
        rows.append(track)
      })
    }
    const sound = () => {
      const count = clips.filter(e=>e.side===selected).length
      const source = mode.value==="device" ? "Reported playback ranges only." : "Includes audio that may never have played."
      find("[data-sound]").textContent = count
        ? "Listening to "+(selected?"B":"A")+" · "+count+(count===1?" clip. ":" clips. ")+source
        : clips.length ? "Silent on "+(selected?"B":"A")+". Switch sides to listen."
        : mode.value==="device" ? "No matched playback ranges. Try source audio."
        : "Silent preview · Scrub or play to follow both timelines."
    }
    const updateAudio = () => {
      stop()
      clips = tracks(state.sides,state.wav,mode.value === "device")
      sound()
    }
    const open = async (input,demo = false) => {
      const current = ++revision
      stop()
      try {
        const {original,candidate,wav} = await input
        if (current !== revision) return
        const pairData = recordings ? recordedPair(original,candidate) : pair(original,candidate)
        tracks(pairData.sides,wav,false)
        error("")
        const summary = playbackSummary(pairData.sides,pairData.fork)
        const points = Array.from(new Set(pairData.sides.flatMap(s=>s.events.map(e=>e.offset_ms)))).sort((a,b)=>a-b)
        state = {...pairData,wav,summary,points}
        mode.value = "source"
        updateAudio()
        find("[data-label]").textContent = recordings
          ? "A · " + original.session_id + "  /  B · " + candidate.session_id
          : (demo ? "Simulated example · " : "") + original.session_id
        find("[data-title]").textContent = summary.title
        const simulated = state.sides[1].events.some(e=>e.name==="playback.started" && e.evidence==="simulated")
        const [a,b] = summary.starts
        find("[data-explanation]").textContent = demo
          ? (a === b ? "Playback starts before the listener speaks at 3 s. Both policies stop playback."
            : "At 3 s, A cancels pending work. B continues and starts playback at " + show("first_playback_ms",b) + ".")
          : a==null || b==null ? "Only playback.started events count. Generated audio alone cannot confirm playback."
          : "A at "+show("first_playback_ms",a)+" · B at "+show("first_playback_ms",b)+(simulated ? " · Simulated playback on B" : " · Based on reported starts")
        inspect = state.sides.map(({events})=>({events,box:el("div","","ec-detail")}))
        find("[data-inspect]").replaceChildren(...inspect.map(side => side.box))
        find("[data-metrics]").replaceChildren(...differences(state.sides,state.fork).map(({key,label,values}) => {
          const row = el("tr","")
          row.append(el("td",label,"text-left"))
          values.forEach((value,i)=>row.append(el("td",show(key,value,i===2),i===2 && value ? "ec-change" : "")))
          return row
        }))
        find("[data-window]").textContent = state.fork ? "From "+timecode(state.fork) : "Full session"
        slider.max = state.duration
        play.disabled = slider.disabled = !state.duration
        render()
        seek(state.fork)
        return true
      } catch (e) {
        if (revision === current) error(e instanceof SyntaxError ? "The JSON file could not be read." : e.message)
        return false
      }
    }
    const policies = find("[data-policies]")
    if (policies) policies.onchange = async () => {
      const reports = find("[data-reports]")
      reports.replaceChildren()
      policies.disabled = true
      const failure = find("[data-policy-error]")
      failure.textContent = ""
      try {
        for (const report of await walkbotBatch([...policies.files])) {
          const section = el("div","","rounded-lg bg-base-100 p-3")
          const {pairs,mean_delta} = report.summary.first_playback_ms
          section.append(el("strong",report.name),el("p","Mean first playback change "+show("first_playback_ms",mean_delta,true)+" · "+pairs+" timed pairs"),
            el("p",report.regressions.length+" slower or missing out of "+report.runs.length+" sessions"))
          const ranked = report.regressions.map(r=>r.session_id)
          for (const id of [...new Set([...ranked,...report.runs.map(r=>r.original.session_id)])]) {
            const run = report.runs.find(r=>r.original.session_id===id)
            const change = run.candidate.comparison.first_playback_ms
            const label = change.observed!=null && change.alternative==null ? "missing playback" : show("first_playback_ms",change.delta,true)
            const button = el("button",id+" · "+label,"block text-primary hover:underline break-all")
            button.type = "button"
            button.onclick = async () => {
              await open({...run,wav:[]})
              find("[data-label]").textContent = report.name+" · simulated · "+id
              play.scrollIntoView({block:"center"})
            }
            section.append(button)
          }
          reports.append(section)
        }
      } catch (e) { failure.textContent = e instanceof SyntaxError ? "Choose valid JSON exports." : e.message }
      finally { policies.disabled = false; policies.value = "" }
    }
    play.onclick = async () => {
      if (audio) return stop()
      if (position >= state.duration) seek(0)
      let active
      try {
        context ??= new AudioContext()
        active = audio = new CompareAudio(context,clips,selected,()=>error("Some WAV files could not be decoded."))
        playback(true)
        await context.resume()
        if (active !== audio || !await active.start(position)) return
        const tick = () => {
          if (audio !== active) return
          seek(active.position())
          if (position >= state.duration) return stop()
          active.fill()
          raf = requestAnimationFrame(tick)
        }
        tick()
      } catch {
        if (audio === active || !active) { stop(); error("Audio playback is unavailable. Use the scrubber to inspect the traces.") }
      }
    }
    buttons.forEach((button,i) => button.onclick = () => {
      selected = i
      buttons.forEach((node,j)=>node.setAttribute("aria-pressed",String(i===j)))
      audio?.select(i)
      if (state) sound()
    })
    slider.disabled = true
    slider.oninput = () => { stop(); seek(Number(slider.value)) }
    mode.onchange = () => { if (state) updateAudio() }
    const release = observePlayer(this.el,stop,render)
    this.cleanup = () => {
      this.el.oncomparison = null
      this.el.ondrop = this.el.ondragover = this.el.ondragleave = null
      revision++
      release()
      stop()
      context?.close()
    }
    if (recordings) {
      const [original,candidate] = JSON.parse(recordings)
      open({original,candidate,wav:[]})
      return
    }
    files.onchange = () => {
      if (files.files.length) open(readPair([...files.files]))
      files.value = ""
    }
    this.el.ondragover = event => {
      if (!event.dataTransfer.types.includes("Files")) return
      event.preventDefault()
      this.el.classList.add("ec-drop")
    }
    this.el.ondragleave = event => {
      if (!this.el.contains(event.relatedTarget)) this.el.classList.remove("ec-drop")
    }
    this.el.ondrop = event => {
      event.preventDefault()
      this.el.classList.remove("ec-drop")
      if (event.dataTransfer.files.length) open(readPair([...event.dataTransfer.files]))
    }
    const example = () => open(demoPair(new URLSearchParams(location.search)),true)
    find("[data-example]").onclick = example
    this.el.oncomparison = open
    example()
  },
  destroyed() { this.cleanup() }
}
