import {test} from "node:test"
import assert from "node:assert/strict"
import {pair, tracks, differences, CompareAudio} from "../experiment_compare.js"

const output = {name:"audio.output", audio_file:"story.wav", request_id:"r", track:"synthesis",
  offset_ms:400, duration_ms:1800, audio_url:"/logs/malicious/audio/input"}
const started = {name:"playback.started", offset_ms:500, request_id:"r", track:"playback", attributes:{audio_id:"a"}}
const end = {name:"playback.interrupted", offset_ms:1500, request_id:"r", track:"playback",
  attributes:{audio_id:"a", position_ms:1000}}
const before = {session_id:"story",events:[end,output,started]}
const after = {session_id:"story",events:[{...started,offset_ms:0}]}
const file = {name:"story.wav"}
test("align traces by time, allow a zero start and keep missing numbers unknown",()=>{
  const {sides,duration} = pair(before,after)
  assert.equal(duration,2200)
  const rows = differences(sides)
  assert.deepEqual(rows.find(row=>row.key==="first_playback_ms").values,[500,0,-500])
  assert.deepEqual(rows.find(row=>row.key==="interruptions").values,[1,0,-1])
  assert.deepEqual(differences(pair(before,{...after, events:[]}).sides)[0].values,[500,null,null])
})
test("only selected local audio, with device playback limited to acknowledged samples",()=>{
  const source = pair(before,after).sides
  assert.equal(source[0].events[0].audio_url,null)
  assert.equal(tracks(source,[],false).length,0)
  const device = tracks(source,[file],true)
  assert.deepEqual(device.map(e=>[e.side,e.offset_ms,e.duration_ms,e.file]),[[0,500,1000,file]])
  assert.equal(tracks(source,[file],false)[0].offset_ms,400)
  assert.throws(()=>tracks(source,[file,file],false),/duplicate/i)
})
test("never combine partial timelines or unrelated sessions",()=>{
  for (const bad of [{session_id:"other"},{truncated:true},{next_offset:50},
                     {events:[{name:"broken",offset_ms:-1}]},{events:[null]}]) {
    assert.throws(()=>pair(before,{...after,...bad}))
  }
})
test("one clock schedules both sources at aligned offsets and switches audio without a seek",async()=>{
  const connections=[], starts=[], buses=[]
  const ctx = {currentTime:4,destination:{},createGain() {
    const bus = {gain:{value:0},connect(){},disconnect(){}}
    buses.push(bus)
    return bus
  },createBufferSource(){return {
    connect(bus){connections.push(bus)},start(...args){starts.push(args)},stop(){}
  }}}
  const audio = new CompareAudio(ctx,tracks(pair(before,before).sides,[file],false),0,assert.fail)
  audio.load = async()=>({duration:1.8})
  await audio.start(900)
  assert.deepEqual(connections,buses)
  assert.deepEqual(starts,[[4,0.5,1.3],[4,0.5,1.3]])
  assert.deepEqual(buses.map(b=>b.gain.value),[1,0])
  ctx.currentTime = 5
  audio.select(1)
  assert.deepEqual(buses.map(b=>b.gain.value),[0,1])
  assert.equal(Math.round(audio.position()),1900)
  audio.stop()
})

test("read an SDK bundle or recognize the fork when files are reversed",async()=>{
  const {readPair} = await import("../experiment_compare.js")
  const json = value => new File([JSON.stringify(value)],"test.json")
  const candidate = {...after, fork_at_ms:50}
  const expected = {original:before,candidate,wav:[file]}
  assert.deepEqual(await readPair([json({original:before,candidate}),file]),expected)
  assert.deepEqual(await readPair([json(candidate),file,json(before)]),expected)
  await assert.rejects(readPair([file]),/bundle/)
})

test("policy batches separate lost responses from paired latency",async()=>{
  const {walkbotBatch} = await import("../experiment_compare.js")
  const {exampleTrace} = await import("../../../sdk/examples/walkbot-policy.mjs")
  const file = trace=>({text:async()=>JSON.stringify(trace),size:500})
  const missing = {...exampleTrace,session_id:"missing",events:exampleTrace.events.filter(e=>e.id!=="d")}
  const [cancel,keep] = await walkbotBatch([file(exampleTrace),file(missing)])
  assert.equal(cancel.regressions[0].lost_playback,true)
  assert.equal(cancel.summary.first_playback_ms.pairs,1)
  assert.equal(keep.summary.first_playback_ms.mean_delta,-4000)
  await assert.rejects(walkbotBatch([file(exampleTrace),file(exampleTrace)]),/distinct/)
})
