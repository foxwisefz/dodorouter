import {test} from "node:test"
import assert from "node:assert/strict"
import {connectGemini} from "../voice_replay.js"

test("live trial uses saved PCM, passes instructions and silence and drains replies",async()=>{
  const sent = [], heard = []
  const socket = {send:data=>sent.push(JSON.parse(data)),close(){this.closed=true}}
  const event = obj=>socket.onmessage({data:JSON.stringify(obj)})
  const waiting = connectGemini(socket,{instructions:"Short",silence:"420",signal:new AbortController().signal,
    audio:(bytes,rate)=>heard.push([...bytes,rate])})
  socket.onopen()
  assert.equal(sent[0].setup.realtimeInputConfig.automaticActivityDetection.silenceDurationMs,420)
  assert.equal(sent[0].setup.systemInstruction.parts[0].text,"Short")
  event({setupComplete:{}})
  const transport = await waiting
  transport.send({pcm:new Uint8Array([0,128]),rate:16000})
  assert.equal(sent[1].realtimeInput.audio.data,"AIA=")
  const drain = transport.finish()
  assert.equal(sent[2].realtimeInput.audioStreamEnd,true)
  event({serverContent:{modelTurn:{parts:[{inlineData:{mimeType:"audio/pcm;rate=24000",data:"AIA="}}]},turnComplete:true}})
  await drain
  assert.deepEqual(heard,[[0,128,24000]])
  transport.close()
  assert.ok(socket.closed)
})

test("stop cancels setup and closes the session", async()=>{
  const controller = new AbortController()
  const socket = {close(){this.closed=true}}
  const waiting = connectGemini(socket,{signal:controller.signal})
  controller.abort()
  await assert.rejects(waiting,/Stopped/)
  assert.ok(socket.closed)
})

test("Gemini 4 waits through an intermediate utterance until idle", async () => {
  const socket = {send(){}, close(){}}
  const waiting = connectGemini(socket, {signal: new AbortController().signal})
  socket.onopen()
  socket.onmessage({data: JSON.stringify({setupComplete:{}})})
  const transport = await waiting
  let finished = false
  const drain = transport.finish().then(() => { finished = true })
  socket.onmessage({data: JSON.stringify({serverContent:{turnComplete:true,interactionStatus:"IN_PROGRESS"}})})
  await Promise.resolve()
  const early = finished
  socket.onmessage({data: JSON.stringify({server_content:{interaction_status:"IDLE"}})})
  await drain
  transport.close()
  assert.equal(early, false)
})

import VoiceReplay from "../voice_replay.js"

function mountReplay(t) {
  const controls = {}
  const pick = selector => controls[selector] ??= {hidden:false,disabled:false,textContent:"",focus(){}}
  const form = {querySelector:pick,querySelectorAll:()=>[], reportValidity:()=>true, elements:{namedItem:name=>({value:name==="voice[model]"?"gemini-4-live":"key"})}}
  const hook = {el:{querySelector:selector=>selector==="form"?form:pick(selector),dataset:{router:"example"}}}
  const trace = {session_id:"test",events:[{name:"audio.input",track:"microphone",status:"saved",id:"a",log_id:"log",audio_url:"/logs/log/audio/input",offset_ms:0,duration_ms:166881}]}
  const viewer = {oncomparison:async()=>{}}
  const pair = {querySelector:()=>viewer}
  const original = globalThis.document
  globalThis.document = {getElementById:id=>id==="conversation-player"?{dataset:{trace:JSON.stringify(trace)}}:pair}
  t.after(()=>{VoiceReplay.destroyed.call(hook);globalThis.document=original})
  VoiceReplay.mounted.call(hook)
  return {form,pick,hook,viewer}
}

test("paid replay shows a review even when browser prompts are suppressed", async t=>{
  const {form,pick}=mountReplay(t)
  const before=globalThis.confirm
  globalThis.confirm=()=>false
  t.after(()=>{globalThis.confirm=before})
  await form.onsubmit({preventDefault(){}})
  assert.match(pick("[data-status]").textContent,/gemini-4-live/)
  assert.match(pick("[data-status]").textContent,/2:47/)
  assert.equal(pick("[data-review]").hidden,false)
  pick("[data-cancel]").onclick()
  assert.equal(pick("[data-review]").hidden,true)
})

test("a recording failure is visible and never starts a paid connection",async t=>{
  const {form,pick}=mountReplay(t)
  const original=globalThis.fetch
  globalThis.fetch=async()=>({ok:false})
  t.after(()=>{globalThis.fetch=original})
  await form.onsubmit({preventDefault(){}})
  await pick("[data-start]").onclick()
  assert.match(pick("[data-status]").textContent,/Recording unavailable/)
  assert.equal(pick("[type=submit]").disabled,false)
})

test("confirm runs once, streams microphone audio and opens the comparison", async t=>{
  const {form,pick,viewer} = mountReplay(t)
  const {pcmWav} = await import("../../../sdk/dodo.mjs")
  const original = {fetch:globalThis.fetch, WebSocket:globalThis.WebSocket,location:globalThis.location}
  t.after(()=>Object.assign(globalThis,original))
  let connections=0, result
  const sent=[]
  viewer.oncomparison=async data=>{result=data}
  pick("[data-progress]").removeAttribute=()=>{}
  globalThis.location={href:"https://example.org/sessions/test/timeline#voice-trial",protocol:"https:"}
  globalThis.fetch=async()=>({ok:true,arrayBuffer:async()=>pcmWav(new Uint8Array([1,2]),16000).buffer})
  globalThis.WebSocket=class {
    constructor(url) {
      connections++
      assert.equal(url.searchParams.get("model"),"gemini-4-live")
      assert.equal(url.searchParams.get("router_id"),"example")
      queueMicrotask(()=>this.onopen())
    }
    close(){}
    send(raw) {
      const message=JSON.parse(raw)
      sent.push(message)
      const reply=body=>this.onmessage({data:JSON.stringify(body)})
      if (message.setup) reply({setupComplete:{}})
      if (message.realtimeInput?.audioStreamEnd) {
        reply({serverContent:{modelTurn:{parts:[{inlineData:{mimeType:"audio/pcm;rate=24000",data:"AIA="}}]},turnComplete:true}})
      }
    }
  }
  form.onsubmit({preventDefault(){}})
  assert.equal(connections,0)
  const start=pick("[data-start]")
  await Promise.all([start.onclick(),start.onclick()])
  assert.equal(connections,1)
  assert.equal(sent[1].realtimeInput.audio.data,"AQI=")
  assert.equal(result.wav.length,2)
  assert.equal(result.candidate.events.at(-1).name,"audio.output")
  assert.match(pick("[data-status]").textContent,/Replay complete/)
  assert.equal(pick("[data-stop]").disabled,true)

  viewer.oncomparison=async()=>false
  form.onsubmit({preventDefault(){}})
  await start.onclick()
  assert.match(pick("[data-status]").textContent,/comparison could not open/)
})

test("Stop cancels while loading recordings", async t=>{
  const {form,pick}=mountReplay(t)
  const original=globalThis.fetch
  t.after(()=>{globalThis.fetch=original})
  globalThis.fetch=(_, {signal})=>new Promise((_,reject)=>signal.addEventListener("abort",()=>reject(signal.reason)))
  form.onsubmit({preventDefault(){}})
  const run=pick("[data-start]").onclick()
  assert.match(pick("[data-status]").textContent,/Loading recording/)
  pick("[data-stop]").onclick()
  await run
  assert.match(pick("[data-status]").textContent,/Stopped/)
  assert.equal(pick("[type=submit]").disabled,false)
})
