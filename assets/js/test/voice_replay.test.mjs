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
