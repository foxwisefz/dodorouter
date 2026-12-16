import {replayLive} from "../../sdk/dodo.mjs"
import {traceData} from "./conversation_timeline.js"

// Only the server selects credentials. The same-origin Playground verifies both IDs.
export function connectGemini(socket, {audio, instructions, silence, signal}) {
  return new Promise((resolve,reject) => {
    let reasoning = false, ready = false, done, failDrain, failure, ended = false
    const timeout = setTimeout(() => fail("No response from the live model."),15000)
    function close() {
      ended = true
      signal.removeEventListener("abort", abort)
      clearTimeout(timeout)
      socket.close()
    }
    function fail(message) {
      if (ended) return
      failure = new Error(message)
      close()
      reject(failure)
      failDrain?.(failure)
    }
    const abort = () => fail("Stopped.")
    signal.addEventListener("abort",abort,{once:true})
    if (signal.aborted) return abort()
    socket.binaryType = "arraybuffer"
    socket.onerror = socket.onclose = () => fail("Voice connection closed. Check Playground logs.")
    socket.onopen = () => {
      const setup = {generationConfig:{responseModalities:["AUDIO"]}}
      if (instructions) setup.systemInstruction = {parts:[{text:instructions}]}
      if (silence) setup.realtimeInputConfig = {automaticActivityDetection:{silenceDurationMs:Number(silence)}}
      socket.send(JSON.stringify({setup}))
    }
    socket.onmessage = ({data}) => {
      if (ended) return
      try {
        const msg = JSON.parse(typeof data === "string" ? data : new TextDecoder().decode(data))
        if (msg.error) return fail("Live replay failed. Check the model and Playground logs.")
        if (msg.setupComplete || msg.setup_complete) {
          clearTimeout(timeout)
          ready = true
          resolve({
            send({pcm,rate}) {
              if (failure) throw failure
              if (socket.bufferedAmount > 131072) throw new Error("Voice connection fell behind.")
              const audio = {data:btoa(String.fromCharCode(...pcm)),mimeType:"audio/pcm;rate="+rate}
              socket.send(JSON.stringify({realtimeInput:{audio}}))
            },
            finish() {
              if (failure) throw failure
              return new Promise((yes,no) => {
                const timer = setTimeout(()=>fail("Final voice turn did not finish within 30 seconds."),30000)
                done = () => { clearTimeout(timer); yes() }
                failDrain = e => { clearTimeout(timer); no(e) }
                socket.send(JSON.stringify({realtimeInput:{audioStreamEnd:true}}))
              })
            },
            close
          })
        }
        const event = msg.serverContent || msg.server_content
        if (!ready || !event) return
        for (const part of (event.modelTurn || event.model_turn)?.parts || []) {
          const chunk = part.inlineData || part.inline_data
          const type = chunk?.mimeType || chunk?.mime_type || ""
          if (chunk?.data && type.startsWith("audio/pcm")) {
            audio(Uint8Array.from(atob(chunk.data),c=>c.charCodeAt(0)),Number(/rate=(\d+)/.exec(type)?.[1] || 24000))
          }
        }
        const status = event.interactionStatus || event.interaction_status
        if (status === "IN_PROGRESS") reasoning = true
        else if (status === "IDLE" || (!reasoning && (event.turnComplete || event.turn_complete))) {
          reasoning = false
          done?.()
        }
      } catch { fail("Could not process the live voice response.") }
    }
  })
}

function wait(ms,signal) {
  return new Promise((resolve,reject) => {
    signal.throwIfAborted()
    const abort = () => { clearTimeout(id); reject(signal.reason) }
    const id = setTimeout(()=>{signal.removeEventListener("abort",abort); resolve()},ms)
    signal.addEventListener("abort",abort,{once:true})
  })
}

function clock(ms) {
  const seconds = Math.round(ms / 1000)
  return Math.floor(seconds / 60) + ":" + String(seconds % 60).padStart(2,"0")
}

export default {
  mounted() {
    const form = this.el.querySelector("form")
    const find = selector => form.querySelector(selector)
    const submit = find("[type=submit]")
    const stop = find("[data-stop]")
    const status = find("[data-status]")
    const review = find("[data-review]")
    const start = find("[data-start]")
    const progress = find("[data-progress]")
    const fields = [...form.querySelectorAll("input,select,textarea")]
    let pending
    const reset = () => {
      pending = null
      review.hidden = true
      submit.disabled = submit.hidden = false
      stop.hidden = stop.disabled = true
      progress.hidden = true
      for (const field of fields) field.disabled = false
    }

    stop.onclick = () => this.controller?.abort()
    find("[data-cancel]").onclick = () => {
      reset()
      status.textContent = "Cancelled. No recording was sent."
      submit.focus()
    }

    form.onsubmit = e => {
      e.preventDefault()
      if (submit.disabled || !form.reportValidity()) return
      try {
        const trace = JSON.parse(document.getElementById("conversation-player").dataset.trace)
        const {events} = traceData(trace)
        const clips = events.filter(e=>e.name==="audio.input" && e.track==="microphone")
        if (!clips.length || clips.some(e=>!e.audio_url || e.status!=="saved" || e.attributes?.timing==="approximate")) {
          throw new Error("Replay needs complete microphone clips with recorded start times.")
        }
        const container = document.getElementById("voice-pair")
        const viewer = container?.querySelector("#experiment-compare")
        if (!viewer?.oncomparison) throw new Error("Comparison player unavailable. Reload the page and try again.")
        const duration = Math.max(...clips.map(e=>e.offset_ms+e.duration_ms))
        const field = key => form.elements.namedItem("voice["+key+"]").value.trim()
        const model = field("model")
        if (!model) throw new Error("Enter a Gemini Live model ID.")
        pending = {trace, events, container, viewer, duration, model, key:field("key"),
          instructions:field("prompt"), silence:field("silence"), router:this.el.dataset.router}
        for (const field of fields) field.disabled = true
        submit.hidden = submit.disabled = true
        status.textContent = `Send ${clips.length} microphone ${clips.length===1?"clip":"clips"} to Google (${model})? Replay takes about ${clock(duration)} plus time for the final reply. Provider charges apply. Listen after replay finishes.`
        review.hidden = false
        start.focus()
      } catch (err) {
        reset()
        status.textContent = err.message
      }
    }

    start.onclick = async () => {
      if (!pending || this.controller) return
      const {trace,events,container,viewer,duration,model,key,instructions,silence,router} = pending
      pending = null
      this.controller = new AbortController()
      const {signal} = this.controller
      stop.hidden = stop.disabled = false
      review.hidden = true
      container.hidden = true
      let ticker
      try {
        const wav = [], sources = new Map()
        const recordings = events.filter(e=>e.audio_url)
        progress.hidden = false
        progress.max = recordings.length
        progress.value = 0
        let size = 0
        for (const [index,event] of recordings.entries()) {
          status.textContent = `Loading recording ${index+1} of ${recordings.length}…`
          const response = await fetch(event.audio_url,{signal,redirect:"error"})
          if (!response.ok) throw new Error("Recording unavailable. Reload the timeline and try again.")
          const bytes = new Uint8Array(await response.arrayBuffer())
          size += bytes.length
          if (size > 64 * 1024 * 1024) throw new Error("Recordings exceed 64 MiB.")
          sources.set(event.id,bytes)
          wav.push(new File([bytes],event.log_id+"-"+event.name.split(".")[1]+".wav",{type:"audio/wav"}))
          progress.value = index+1
        }
        const result = await replayLive(trace,{
          readWav:event=>sources.get(event.id),
          writeWav:(file,data)=>wav.push(new File([data],file,{type:"audio/wav"})),
          sleep:ms=>wait(ms,signal),
          connect: async ({audio})=>{
            signal.throwIfAborted()
            status.textContent = "Connecting to "+model+"…"
            progress.removeAttribute("value")
            const url = new URL("/playground/voice",location.href)
            url.protocol = location.protocol === "https:" ? "wss:" : "ws:"
            url.search = new URLSearchParams({router_id:router,provider_key_id:key,model})
            const socket = await connectGemini(new WebSocket(url),{audio,instructions,silence,signal})
            const started = performance.now()
            progress.max = Math.max(1,duration)
            const tick = () => {
              const elapsed = performance.now()-started
              progress.value = Math.min(elapsed,duration)
              status.textContent = elapsed >= duration ? "Waiting for the final reply…" :
                `Replaying ${clock(elapsed)} / ${clock(duration)} · Listen when the comparison is ready.`
            }
            tick()
            ticker = setInterval(tick,1000)
            return socket
          }
        })
        signal.throwIfAborted()
        clearInterval(ticker)
        container.hidden = false
        const opened = await viewer.oncomparison({...result,wav})
        if (opened === false) throw new Error("Replay finished, but the comparison could not open. See the player error below.")
        status.textContent = result.candidate.events.some(e=>e.name==="audio.output")
          ? "Replay complete. Select B below and press Play to hear the generated reply."
          : "Replay finished without reply audio. Check the Playground logs."
      } catch (err) {
        status.textContent = signal.aborted ? "Stopped. Completed calls may be billed." : err.message
      } finally {
        clearInterval(ticker)
        this.controller = null
        reset()
      }
    }
    reset()
    status.textContent = ""
    if (globalThis.location?.hash === "#voice-trial") this.el.closest("details").open = true
  },
  destroyed() { this.controller?.abort() }
}
