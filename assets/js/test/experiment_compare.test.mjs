import {test} from "node:test"
import assert from "node:assert/strict"
import {pair, recordedPair, tracks, differences, CompareAudio} from "../experiment_compare.js"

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

test("the comparison headline separates missing playback from zero and excludes pre-fork activity", async () => {
  const {playbackSummary} = await import("../experiment_compare.js")
  const summary = (a,b,start) => playbackSummary(pair(a,b).sides,start)
  assert.equal(summary(before,after).title,"Playback starts 0.5 s earlier")
  assert.equal(summary(after,before).title,"Playback starts 0.5 s later")
  assert.equal(summary(after,after).title,"Playback starts at the same time")
  assert.equal(summary(before,after,50).title,"No playback start reported for B")
  assert.equal(summary(before,after,600).title,"No playback starts reported")
  const generated = summary({session_id:"story",events:[output]},after)
  assert.equal(generated.title,"No playback start reported for A")
  assert.deepEqual(generated.starts,[null,0])
})

test("timing groups keep evidence in chronological order and reveal interrupted work first", async () => {
  const {moments} = await import("../experiment_compare.js")
  const input = [output,started,end]
  const groups = moments(input,0.02)
  assert.equal(groups.length,2)
  assert.equal(groups[0].highlight,started)
  assert.deepEqual(groups[0].events,[output,started])
  assert.equal(groups[1].warning,true)
  assert.equal(moments([{...started, offset_ms:1500},end],1)[0].highlight,end)
})

test("changing dashboard tabs and hiding the document pause comparison audio", async () => {
  const {observePlayer} = await import("../experiment_compare.js")
  const doc = new EventTarget()
  const widths = []
  let report, count = 0, disconnected = false
  class Resize {
    constructor(callback) { report = width => callback([{contentRect:{width}}]) }
    observe() {}
    disconnect() { disconnected = true }
  }
  const release = observePlayer({ownerDocument:doc},() => count++,w=>widths.push(w),Resize)
  report(640)
  report(640)
  report(0)
  report(640)
  doc.hidden = true
  doc.dispatchEvent(new Event("visibilitychange"))
  release()
  doc.dispatchEvent(new Event("visibilitychange"))
  assert.equal(count,2)
  assert.deepEqual(widths,[640,640])
  assert.ok(disconnected)
})

test("the example carries replay lab timings to both sides of the comparison",async()=>{
  const {demoPair} = await import("../experiment_compare.js")
  for(const [query,a,b] of [["writer=4000&synthesis=300",8300,4300],["writer=500",1000,1000],["writer=-1&synthesis=abc",7300,3300]]) {
    const {original,candidate} = await demoPair(new URLSearchParams(query))
    const comparison = differences(pair(original,candidate).sides)
    assert.deepEqual(comparison[0].values,[a,b,b-a])
  }
})

test("recorded sessions align independently without relaxing local bundle validation",()=>{
  const a = {...before,events:[{...output,audio_url:"/logs/a/audio/output"}]}
  const b = {session_id:"another",events:[{...output,audio_url:"https://invalid.test/clip"}]}
  const {sides,duration,fork} = recordedPair(a,b)
  assert.equal(duration,2200)
  assert.equal(fork,0)
  assert.equal(sides[0].events[0].audio_url,"/logs/a/audio/output")
  assert.equal(sides[1].events[0].audio_url,null)
  assert.throws(()=>pair(a,b),/same session ID/)
  assert.equal(pair(a,a).sides[0].events[0].audio_url,null)
})

test("saved comparison audio uses the same-origin timeline loader",async t=>{
  const id = "/logs/a/audio/output"
  const {sides} = recordedPair({...before,events:[{...output,audio_url:id}]},after)
  const [clip] = tracks(sides,[],false)
  const context = {
    createGain:()=>({gain:{},connect(){},disconnect(){}}),
    decodeAudioData:async bytes=>bytes
  }
  const audio = new CompareAudio(context,[clip],0,assert.fail)
  const bytes = new ArrayBuffer(16)
  t.mock.method(globalThis,"fetch",async (url,opts)=>{
    assert.equal(url,id)
    assert.equal(opts.mode,"same-origin")
    assert.equal(opts.redirect,"error")
    assert.equal(opts.signal,audio.abort.signal)
    return {ok:true,arrayBuffer:async()=>bytes}
  })
  assert.equal(await audio.load(clip),bytes)
  audio.stop()
  assert.equal(audio.abort.signal.aborted,true)
})
