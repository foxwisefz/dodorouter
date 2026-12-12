// node sdk/examples/story-experiment.mjs NEW_DIRECTORY
// No network calls in this example. The two synthetic fixtures use tones.
import {mkdir, writeFile} from "node:fs/promises"
import {join} from "node:path"
import {pathToFileURL} from "node:url"
import {evaluatePolicies, pcmWav, replaySession} from "../dodo.mjs"

const seed = {session_id:"bedtime", events:[
  {id:"kid", offset_ms:0, track:"microphone", name:"user.ask", attributes:{text:"Tell me a story"}}
]}

// Application owns the transcript and decides when to generate, play and
// invite a follow-up. Inject adapters for the real writer, voice and listener.
export function storyApp({invoke, emit, after, simulateInput, overrides, history}) {
  if (history.length) throw new Error("This example needs a fork at zero")
  const messages = []
  let turn = 0
  return async event => {
    const n = ++turn
    messages.push({role:"user", content:event.attributes.text})
    const request_id = overrides.prefix + "-" + n
    const audio_id = request_id + "-segment"
    const playback = {track:"playback", request_id}
    const options = structuredClone(overrides)
    await invoke("write", {messages:structuredClone(messages), options}, async text => {
      messages.push({role:"assistant", content:text})
      emit("story.sentence.ready", {text}, {track:"writing"})
      await invoke("synthesize", {text, options, request_id}, ({audio_file,duration_ms}) => {
        after(options.bufferMs, () => {
          const cause_id = emit("audio.output", {side:"output"}, {
            track:"synthesis", status:"saved", audio_file, duration_ms, request_id, label:options.voice
          })
          emit("playback.started", {audio_id,position_ms:0}, {...playback,cause_id})
          after(duration_ms, async () => {
            emit("playback.completed", {audio_id,position_ms:duration_ms}, playback)
            if (n === 1) {
              await invoke("listener", {text}, question => {
                simulateInput(400, "user.ask", {text:question}, {track:"microphone"})
              })
            }
          })
        })
      })
    })
  }
}

export function examplePolicy(prefix, animal, bufferMs, save) {
  return {
    name:prefix, application:storyApp, isInput:e=>e.id === "kid",
    overrides:{prefix, animal, bufferMs, voice:animal + " chime"},
    effects:{
      write: ({messages, options}) => messages.length === 1 ?
        "Once there was a " + options.animal + "." :
        messages.at(-1).content + " Under the stars.",
      listener: ({text}) => "Where did the " + (text.includes("fox") ? "fox" : "owl") + " sleep?",
      synthesize: async ({request_id, text}) => {
        const rate = 24000
        const samples = new DataView(new ArrayBuffer(rate * 2))
        const frequency = text.includes("owl") ? 330 : 440
        for (let i=0; i<rate; i++) {
          const phase = i / rate
          const wave = Math.sin(2*Math.PI*frequency*phase) * Math.sin(phase*Math.PI)
          samples.setInt16(i*2, Math.round(4500*wave), true)
        }
        const audio_file = request_id + ".wav"
        await save(audio_file, pcmWav(new Uint8Array(samples.buffer), rate))
        return {audio_file, duration_ms:1000}
      }
    }
  }
}

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const dir = process.argv[2]
  if (!dir) throw new Error("Choose a new output directory")
  await mkdir(dir)
  const save = (name, bytes) => writeFile(join(dir,name), bytes, {flag:"wx"})
  const original = await replaySession(seed,examplePolicy("original","fox",2200,save))
  const [report] = await evaluatePolicies([original],[examplePolicy("candidate","owl",300,save)])
  await save("comparison.json", JSON.stringify(report.runs[0],null,2))
  console.table(report.runs[0].candidate.comparison)
}

// Only explicitly supplying these adapters to replaySession makes paid calls.
// Configure hosts and credentials locally. Never obtain either from a trace.
export function storyEffects({writer, narrator, listener, sessionId, save, fetch = globalThis.fetch}) {
  if (!writer?.url || !writer.key || !narrator?.url || !narrator.key || !sessionId ||
      typeof listener !== "function" || typeof save !== "function") {
    throw new Error("Set up both routers, an experiment session ID, listener and WAV writer")
  }
  async function post(router, path, body) {
    const response = await fetch(router.url.replace(/\/$/, "") + "/v1/" + path, {
      method:"POST", redirect:"error", signal:AbortSignal.timeout(60_000),
      headers:{"content-type":"application/json", authorization:"Bearer " + router.key, "x-session-id":sessionId},
      body:JSON.stringify(body)
    })
    if (!response.ok) throw new Error(path + " returned HTTP " + response.status)
    return response
  }
  return {
    listener,
    write:async ({messages,options}) => {
      if (options.prompt) messages.unshift({role:"system",content:options.prompt})
      const response = await post(writer,"chat/completions",{model:options.writer,messages,stream:false})
      const text = (await response.json()).choices?.[0]?.message?.content
      if (typeof text !== "string" || !text.trim()) throw new Error("No sentence from the writer")
      return text
    },
    synthesize:async ({text,options}) => {
      const response = await post(narrator,"audio/speech",{
        model:options.speechModel, voice:options.voice, input:text, response_format:"pcm"
      })
      const pcm = new Uint8Array(await response.arrayBuffer())
      const audio_file = crypto.randomUUID() + ".wav"
      await save(audio_file,pcmWav(pcm,24000))
      return {audio_file,duration_ms:Math.round(pcm.length/48)}
    }
  }
}
