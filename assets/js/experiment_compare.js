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
      createBufferSource: () => ctx.createBufferSource()
    },clips,()=>{},failed)
    this.ctx = ctx
    this.buses = buses
    this.select(selected)
  }
  select(selected) {
    this.buses.forEach((bus,i) => bus.gain.value = Number(i === selected))
  }
  async load(event) { return this.ctx.decodeAudioData(await event.file.arrayBuffer()) }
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

export default {
  mounted() {
    const find = selector => this.el.querySelector(selector)
    const play = find("[data-play]"), slider = find("#compare-position")
    const files = find("#compare-files"), mode = find("#compare-mode")
    const buttons = [...this.el.querySelectorAll("[data-side]")]
    let state, clips, audio, context, raf, selected = 0, revision = 0
    let position = 0, inspect
    const stop = () => {
      cancelAnimationFrame(raf)
      audio?.stop()
      audio = null
      play.textContent = "Play"
    }
    const error = message => { find("[data-error]").textContent = message }
    const seek = at => {
      position = Math.min(state.duration,Math.max(0,Math.round(at)))
      slider.value = position
      find("[data-clock]").textContent = timecode(position) + " / " + timecode(state.duration)
      this.el.style.setProperty("--ec-marker", 100 * position / Math.max(state.duration,1) + "%")
      inspect.forEach(({events,box},side) => {
        const e = events.findLast(e => e.offset_ms <= position)
        if (e === box.current && box.textContent) return
        box.current = e
        box.replaceChildren(el("div", names[side] + (e ? " · " + timecode(e.offset_ms) : ""), "text-xs opacity-70"))
        box.append(el("div", e ? e.label : "Waiting for first event", "font-medium mt-1"))
        if (e) box.append(el("div",[e.track,e.evidence,e.status].filter(x => typeof x === "string").join(" · "), "text-xs opacity-75"))
      })
    }
    const render = () => {
      if (!state) return
      const rows = find("[data-rows]")
      rows.replaceChildren()
      const width = Math.max(100,rows.clientWidth)
      const ruler = el("div","","ec-ruler")
      for (const {text,x} of rulerTicks(state.duration,width).ticks) {
        if (x && width - x < 58) continue
        const tick = el("span",text)
        tick.style.left = x + "px"
        ruler.append(tick)
      }
      rows.append(ruler)
      state.sides.forEach(({events},i) => {
        rows.append(el("div",names[i] + " · " + events.length + " events","ec-title"))
        const track = el("div","","ec-track")
        const lanes = []
        const scale = width / Math.max(1,state.duration)
        // Cluster dense sequences while leaving every event available to the scrubber.
        const groups = new Map()
        for (const e of events) {
          const key = Math.floor(e.offset_ms * scale / 28)
          if (!groups.has(key)) groups.set(key,[])
          groups.get(key).push(e)
        }
        for (const group of groups.values()) {
          const first = group[0]
          const highlight = group.find(e => /interrupt|cancel|discard|error/.test(e.name)) ||
            group.find(e => e.name === "playback.started") ||
            group.find(e => e.name === "audio.output") || first
          const title = highlight.label + (group.length > 1 ? " +" + (group.length - 1) : "")
          const anchor = highlight.offset_ms * scale
          const span = Math.min(width,Math.max(32, highlight.duration_ms * scale, Math.min(164,title.length * 6 + 22)))
          const x = anchor + span <= width ? anchor : Math.max(0,anchor - span)
          let lane = lanes.findIndex(end => end + 3 <= x)
          if (lane < 0) lane = lanes.length
          lanes[lane] = x + span
          const pin = el("button",title,"ec-event")
          pin.type = "button"
          pin.title = group.map(e => timecode(e.offset_ms) + " · " + e.label).join("\n")
          pin.setAttribute("aria-label",pin.title)
          const warning = group.some(e => /interrupt|cancel|discard|error/.test(e.name))
          pin.style.setProperty("--at",Math.max(0,Math.min(anchor - x,span - 3)) + "px")
          pin.style.setProperty("--ink", warning ? "var(--color-error)" : i ? "var(--color-primary)" : "#148785")
          Object.assign(pin.style,{left:x+"px",top:(5+lane*24)+"px",width:span+"px"})
          pin.onclick = event => {
            event.stopPropagation()
            stop()
            seek(highlight.offset_ms)
            const box = inspect[i].box
            box.current = null
            box.replaceChildren(el("div", names[i], "text-xs opacity-70"))
            for (const e of group) {
              const entry = el("details","mt-1")
              entry.append(el("summary",timecode(e.offset_ms) + " · " + e.label,"cursor-pointer"))
              entry.append(el("pre",JSON.stringify(e,null,2),"text-xs whitespace-pre-wrap"))
              box.append(entry)
            }
          }
          track.append(pin)
        }
        track.style.height = Math.max(1,lanes.length)*24 + 7 + "px"
        track.onclick = e => { stop(); seek(e.offsetX / width * state.duration) }
        rows.append(track)
      })
    }
    const updateAudio = () => {
      stop()
      clips = tracks(state.sides,state.wav,mode.value === "device")
      find("[data-sound]").textContent = clips.length
        ? names.map((name,i) => name + " · " + clips.filter(c => c.side === i).length + " clips").join("    /    ")
        : "Silent timeline · " + (mode.value === "device" ? "No matched playback ranges." : "No matching WAV files.")
    }
    const open = async (input,demo = false) => {
      const current = ++revision
      stop()
      try {
        const {original,candidate,wav} = await input
        if (current !== revision) return
        const next = pair(original,candidate)
        tracks(next.sides,wav,false)
        error("")
        state = {...next,wav}
        mode.value = "source"
        updateAudio()
        find("[data-label]").textContent = (demo ? "Simulated Walkbot example · " : "") + original.session_id
        inspect = state.sides.map(({events})=>({events,box:el("div","","ec-detail")}))
        find("[data-inspect]").replaceChildren(...inspect.map(side => side.box))
        find("[data-metrics]").replaceChildren(...differences(state.sides,state.fork).map(({key,label,values}) => {
          const row = el("tr","")
          row.append(el("td",label,"text-left"))
          values.forEach((value,i)=>row.append(el("td",show(key,value,i===2),i===2 && value ? "ec-change" : "")))
          return row
        }))
        find("[data-window]").textContent = "Events from " + timecode(state.fork) + " · A dash means no measurement. Candidate playback may be simulated."
        slider.max = state.duration
        play.disabled = slider.disabled = !state.duration
        render()
        seek(0)
      } catch (e) {
        if (revision === current) error(e instanceof SyntaxError ? "The JSON file could not be read." : e.message)
      }
    }
    const policies = find("[data-policies]")
    if (policies) policies.onchange = async () => {
      const reports = find("[data-reports]")
      reports.replaceChildren()
      policies.disabled = true
      error("")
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
      } catch (e) { error(e instanceof SyntaxError ? "Choose valid JSON exports." : e.message) }
      finally { policies.disabled = false; policies.value = "" }
    }
    play.onclick = async () => {
      if (audio) return stop()
      if (position >= state.duration) seek(0)
      let active
      try {
        context ??= new AudioContext()
        active = audio = new CompareAudio(context,clips,selected,()=>error("Some WAV files could not be decoded."))
        play.textContent = "Pause"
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
    })
    slider.disabled = true
    slider.oninput = () => { stop(); seek(Number(slider.value)) }
    mode.onchange = () => { if (state) updateAudio() }
    files.onchange = () => {
      if (files.files.length) open(readPair([...files.files]))
      files.value = ""
    }
    const example = () => open(experiment(exampleTrace,false).then(candidate => ({
      original:exampleTrace,candidate,wav:[]
    })),true)
    find("[data-example]").onclick = example
    let lastWidth = 0
    const observer = new ResizeObserver(([entry]) => {
      if (entry.contentRect.width === lastWidth) return
      lastWidth = entry.contentRect.width
      render()
    })
    observer.observe(this.el)
    this.cleanup = () => { this.el.oncomparison = null; revision++; observer.disconnect(); stop(); context?.close() }
    this.el.oncomparison = open
    example()
  },
  destroyed() { this.cleanup() }
}
