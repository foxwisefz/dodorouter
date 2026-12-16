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

export default {
  mounted() {
    const form = this.el.querySelector("form")
    const submit = form.querySelector("[type=submit]")
    const stop = form.querySelector("[data-stop]")
    const status = form.querySelector("[data-status]")
    stop.onclick = () => this.controller?.abort()
    form.onsubmit = async e => {
      e.preventDefault()
      if (submit.disabled || !confirm("Send saved microphone audio to the selected Google model? Provider charges apply.")) return
      const values = new FormData(form)
      const field = key => values.get("voice["+key+"]")
      this.controller = new AbortController()
      const {signal} = this.controller
      submit.disabled = true
      stop.disabled = false
      const container = document.getElementById("voice-pair")
      container.hidden = true
      try {
        const trace = JSON.parse(document.getElementById("conversation-player").dataset.trace)
        const {events} = traceData(trace)
        const wav = [], sources = new Map()
        status.textContent = "Loading recordings…"
        let size = 0
        for (const event of events.filter(e=>e.audio_url)) {
          const response = await fetch(event.audio_url,{signal,redirect:"error"})
          if (!response.ok) throw new Error("Recording unavailable.")
          const bytes = new Uint8Array(await response.arrayBuffer())
          size += bytes.length
          if (size > 64 * 1024 * 1024) throw new Error("Recordings exceed 64 MiB.")
          sources.set(event.id,bytes)
          wav.push(new File([bytes],event.log_id+"-"+event.name.split(".")[1]+".wav",{type:"audio/wav"}))
        }
        const result = await replayLive(trace,{
          readWav:event=>sources.get(event.id),
          writeWav:(file,data)=>wav.push(new File([data],file,{type:"audio/wav"})),
          sleep:ms=>wait(ms,signal),
          connect:({audio})=>{
            signal.throwIfAborted()
            status.textContent = "Replaying saved audio in real time…"
            const url = new URL("/playground/voice",location.href)
            url.protocol = location.protocol === "https:" ? "wss:" : "ws:"
            url.search = new URLSearchParams({router_id:this.el.dataset.router,provider_key_id:field("key"),model:field("model")})
            return connectGemini(new WebSocket(url),{audio, instructions:field("prompt"),silence:field("silence"),signal})
          }
        })
        signal.throwIfAborted()
        container.hidden = false
        await container.querySelector("#experiment-compare").oncomparison({...result,wav})
        status.textContent = "B contains generated audio. Device playback is unknown."
      } catch (err) {
        status.textContent = signal.aborted ? "Stopped. Completed calls may be billed." : err.message
      } finally { submit.disabled = false; stop.disabled = true }
    }
  },
  destroyed() { this.controller?.abort() }
}
