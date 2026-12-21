import {test} from "node:test"
import assert from "node:assert/strict"
import {filterMoments, traceData, slots, playbackEvidence, relationships, timecode, TimelineAudio} from "../conversation_timeline.js"

test("stable ties, concurrent endings and single zero-length traces", () => {
  const trace = traceData({events: [
    {id:"c", offset_ms:1550}, {id:"a", offset_ms:0, duration_ms:3700}, {id:"b", offset_ms:0}
  ]})
  assert.deepEqual(trace.events.map(e => e.id), ["a","b","c"])
  assert.equal(trace.duration, 3700)
  assert.equal(traceData({events:[{offset_ms:0}]}).duration, 0)
  assert.equal(timecode(3601234), "1:00:01.234")
})

test("markers at equal timestamps stay clickable, including at the right edge", () => {
  const events = [{offset_ms:0,duration_ms:20},{offset_ms:0,duration_ms:0},
    {offset_ms:200,duration_ms:0},{offset_ms:200,duration_ms:0}]
  const placed = slots(events, 200, 400)
  assert.deepEqual(placed.map(p => p.row), [0,1,0,1])
  assert.equal(placed[0].width, 40)
  for (const p of placed) assert.ok(p.x >= 0 && p.x + p.width <= 400)
  assert.equal(slots(events.slice(0,1),0,300)[0].x, 0)
})

test("playback position belongs to the device, never inferred from synth or source clips", () => {
  const attrs = {position_ms:1234}
  assert.equal(playbackEvidence({track:"model", name:"audio.output", attributes:attrs}), null)
  assert.equal(playbackEvidence({track:"synthesis", name:"synthesis.completed", attributes:attrs}), null)
  assert.match(playbackEvidence({track:"playback", name:"playback.interrupted", attributes:attrs}), /Interrupted.*00:01.234/)
  assert.match(playbackEvidence({track:"playback", name:"playback.discarded", attributes:{}}), /Discarded/)
  assert.doesNotMatch(playbackEvidence({track:"playback", name:"playback.started", attributes:{}}), /played/i)
})

test("causal and hierarchical navigation resolves direct links and avoids self-links", () => {
  const root = {id:"request:1", span_id:"writer", request_id:"rq"}
  const cause = {id:"app:2", event_id:"2"}
  const child = {id:"app:3", span_id:"reader", parent_span_id:"writer", cause_id:"2"}
  const events = [root,cause,child]
  assert.deepEqual(relationships(child,events).map(r=>r.event), [root,cause])
  assert.deepEqual(relationships(root,events).map(r=>r.event), [child])
  assert.deepEqual(relationships(cause,events).map(r=>r.event), [child])
})

test("only local audio endpoints are playable", () => {
  const paths = ["/logs/test-1/audio/input", "https://example.org/audio", "//example.org/audio", "/admin", "/logs/../audio/output"]
  const trace = traceData({events:paths.map(audio_url => ({audio_url, duration_ms:200}))})
  assert.deepEqual(trace.events.map(e=>e.audio_url).filter(Boolean), [paths[0]])
})

test("simultaneous audio uses one clock, seek trims prior samples and pause stops scheduled clips", async () => {
  const starts = []
  let stopped = 0
  const ctx = {currentTime:4, destination:{}, createBufferSource(){
    return {connect(){}, start(...args){starts.push(args)}, stop(){stopped++}}
  }}
  const clips = [{offset_ms:0, duration_ms:3000}, {offset_ms:2000, duration_ms:3000}]
  const audio = new TimelineAudio(ctx, clips, () => {}, () => {})
  audio.load = async () => ({duration:3})
  await audio.start(1000)
  assert.deepEqual(starts, [[4,1,2],[5,0,3]])
  ctx.currentTime = 4.5
  assert.equal(audio.position(),1500)
  audio.stop()
  assert.equal(stopped,2)
})

test("pausing during asynchronous decode cannot start stale audio", async () => {
  let resolve
  const pending = new Promise(done => {resolve = done})
  const audio = new TimelineAudio({currentTime:1}, [{offset_ms:0,duration_ms:500}], () => {}, assert.fail)
  audio.load = () => pending
  const play = audio.start(0)
  audio.stop()
  resolve({duration:0.5})
  assert.equal(await play, false)
})

test("selection counts overlapping requests once, distinguishes missing cost and looks only at device starts", async () => {
  const {windowSummary} = await import("../conversation_timeline.js")
  const events = [
    {offset_ms:0, duration_ms:1500, name:"request", log_id:"abc", attributes:{cost_usd:"0.0625"}},
    {offset_ms:100, duration_ms:20, name:"request", log_id:"gone", attributes:{cost_usd:"20"}},
    {offset_ms:1100, duration_ms:0, name:"audio.output", log_id:"abc"},
    {offset_ms:1200, duration_ms:0, name:"request", log_id:"none", attributes:{cost_usd:null}},
    {offset_ms:1250, duration_ms:0, name:"playback.started", track:"playback"}
  ]
  const summary = windowSummary(events,1500,1000)
  assert.equal(summary.cost,0.0625)
  assert.equal(summary.unpriced,1)
  assert.equal(summary.count,2)
  assert.equal(summary.firstPlayback,250)
  assert.equal(windowSummary(events,1000,1150).firstPlayback,null)
})

test("ruler ticks land on exact clock values at uneven zoom and for zero duration", async () => {
  const {rulerTicks} = await import("../conversation_timeline.js")
  assert.deepEqual(rulerTicks(10000,932).ticks.map(t=>t.text),
    ["00:00","00:01","00:02","00:03","00:04","00:05","00:06","00:07","00:08","00:09","00:10"])
  assert.equal(rulerTicks(0,300).ticks.length,1)
  const tiny = rulerTicks(1,6000).ticks
  assert.deepEqual(tiny.map(t=>t.text),["00:00.000","00:00.001"])
  assert.equal(rulerTicks(7000,400).ticks[1].x, 2000 * 400 / 7000)
})

const source = {name:"audio.output", request_id:"rq", duration_ms:6000, audio_url:"/logs/example/audio/output"}
const report = (phase, at, position_ms) => ({name:"playback." + phase, offset_ms:at, track:"playback",
  request_id:"rq", attributes:{audio_id:"segment",position_ms}})

test("device monitor uses reported start and only the acknowledged clip slice", async () => {
  const {deviceClips} = await import("../conversation_timeline.js")
  const events = [source, report("started",5000,1000), report("progress",5300,1300), report("interrupted",6500,2500)]
  const clips = deviceClips(events)
  assert.equal(clips.length,1)
  assert.equal(clips[0].offset_ms,5000)
  assert.equal(clips[0].duration_ms,1500)
  assert.equal(clips[0].source_ms,1000)
  const starts = []
  const context = {currentTime:9,createBufferSource(){
    return {connect(){}, start(...args){starts.push(args)}, stop(){}}
  }}
  const audio = new TimelineAudio(context, clips, ()=>{}, assert.fail)
  audio.load = async () => ({duration:6})
  await audio.start(5500)
  assert.deepEqual(starts, [[9,1.5,1]])
  assert.equal(deviceClips([source, report("started",0), report("progress",1200,1200),report("completed",1800)])[0].duration_ms,1200)
})

test("ambiguous, discarded, missing and invalid playback evidence stays silent", async () => {
  const {deviceClips} = await import("../conversation_timeline.js")
  const start = report("started",0), end = report("completed",2000,2000)
  for (const events of [
    [start,end], [source,start], [source,end], [source,start,report("completed",2000)],
    [source,start,report("discarded",2),end], [source,start,start,end], [source,source,start,end],
    [source,start,{...end,request_id:"different"}], [source,start,{...end,attributes:{audio_id:"other",position_ms:150}}],
    [source,{...start,request_id:null},end], [source,start,report("progress",1000,2400),end],
    [source,start,report("interrupted",100,100),end], [source,start,report("progress",100,"200")],
    [source,report("started",0,3000),end], [source,report("started",0,7000),report("completed",2000,9000)]
  ]) assert.deepEqual(deviceClips(events),[])
})

test("Fork here visibly labels the control and sends the playhead position", async () => {
  const {ConversationTimeline} = await import("../conversation_timeline.js")
  const old = globalThis.document
  globalThis.document = {createElement:()=>({
    classList:{add(){}}, children:[], append(...nodes){ this.children.push(...nodes) },
    setAttribute(key,value){ this[key]=value }, addEventListener(key,fn){ this[key]=fn }
  })}
  try {
    let bar, action
    ConversationTimeline.transport.call({duration:2500,position:111.5,pause(){},
      el:{dataset:{fork:"enabled"},append(el){bar=el}},pushEvent(...args){action=args}})
    const fork = bar.children.find(e=>e.title==="Fork here")
    assert.equal(fork.textContent,"Fork here")
    fork.click()
    assert.deepEqual(action.slice(0,2),["fork_here",{ms:111}])
  } finally { globalThis.document = old }
})

test("highlights surface the first device start, reports of repeated requests and every interruption",async()=>{
  const {filterMoments} = await import("../conversation_timeline.js")
  const events = [
    {name:"request",status:"success"},
    {name:"playback.started"},
    {name:"playback.progress"},
    {name:"playback.started"},
    {name:"user.repeated"},
    {name:"story.generation.cancelled",interruption:true},
    {name:"request",status:"error"},
    {name:"input_transcript",label:"Just do it!"}
  ]
  assert.deepEqual(filterMoments(events,"highlights"),[events[1],events[4],events[5],events[6],events[7]])
  assert.deepEqual(filterMoments(events,"interruptions"),[events[5]])
  assert.deepEqual(filterMoments(events,"all"),events)
})

test("the player distinguishes microphone recordings, reply markers and readable transcripts", async()=>{
  const {voiceTracks,filterMoments} = await import("../conversation_timeline.js")
  const {events} = traceData({events:[
    {name:"audio.input",track:"microphone",duration_ms:1200,audio_url:"/logs/a/audio/input"},
    {name:"input_transcript",track:"microphone",label:"Hi"},
    {name:"first_reply_audio",track:"model",log_id:"a",offset_ms:12398},
    {name:"output_transcript",track:"model",log_id:"a",label:"Hello",offset_ms:12398},
    {name:"output_transcript",track:"model",log_id:"a",label:"there",offset_ms:13157},
    {name:"audio.output",track:"model",log_id:"b",duration_ms:700,audio_url:"/logs/b/audio/output",offset_ms:18000},
    {name:"output_transcript",track:"model",log_id:"b",label:"Recorded",offset_ms:18000},
    {name:"output_transcript",track:"model",log_id:"c",offset_ms:20000}
  ]})
  const v=voiceTracks(events)
  assert.equal(v.microphones,1)
  assert.equal(v.recordings,1)
  assert.deepEqual(v.missing.map(e=>e.label),["Hello","there"])
  assert.deepEqual(v.replies.map(e=>e.offset_ms),[12398,18000])
  assert.deepEqual(filterMoments(events,"transcript").map(e=>e.label),["Hi","Hello","there","Recorded"])
  assert.match(voiceTracks(events.slice(0,5)).summary,/Microphone recorded.*Model replies.*transcript only/i)
  assert.match(voiceTracks(events.slice(0,3)).summary,/model audio unavailable/i)
})

test("browser narration uses only a local voice and cancels on pause, interruption and new replies", async()=>{
  const {ReplyReader} = await import("../conversation_timeline.js")
  let voices=[{localService:false,default:true}],spoken=[],cancelled=0
  const synth={getVoices:()=>voices,speak:u=>spoken.push(u),cancel:()=>cancelled++}
  const reader=new ReplyReader(synth,class {constructor(text){this.text=text}},assert.fail)
  const cue=(log_id,label,offset_ms)=>({name:"output_transcript",log_id,label,offset_ms})
  const cues=[cue("a","One",10),cue("a","Two",20),{interruption:true,offset_ms:25},cue("b","Three",30),cue("c","Four",50)]
  assert.equal(reader.available(),false)
  voices.push({localService:true})
  assert.equal(reader.available(),true)
  reader.start(cues,10)
  reader.tick(9)
  assert.equal(spoken.length,0)
  reader.tick(21)
  reader.tick(22)
  assert.deepEqual(spoken.map(u=>u.text),["One","Two"])
  assert.equal(spoken[0].voice,voices[1])
  assert.equal(cancelled,0)
  reader.tick(26)
  assert.equal(cancelled,1)
  reader.tick(51)
  assert.equal(cancelled,2)
  reader.stop()
  assert.equal(cancelled,3)
  reader.start(cues,49)
  reader.tick(52)
  assert.equal(spoken.at(-1).text,"Four")
  assert.equal(spoken.length,5)
})

test("simulated playback never becomes evidence of device playback",async()=>{
  const {deviceClips,windowSummary} = await import("../conversation_timeline.js")
  const events=[source,...[report("started",0),report("completed",1500,1500)].map(e=>({...e,status:"simulated"}))]
  assert.equal(windowSummary(events,0,10000).firstPlayback,null)
  assert.deepEqual(deviceClips(events),[])
  assert.match(playbackEvidence(events[1]),/simulated/i)
})

test("memory operations and reconnect observations stay on a dedicated lane", () => {
  const {events} = traceData({events: [{name:"context.started", track:"memory"}, {name:"memory.availability",track:"memory"}]})
  assert.deepEqual(events.map(e => e.track), ["memory","memory"])
  assert.deepEqual(filterMoments([...events,{track:"application"}],"memory"),events)
})
