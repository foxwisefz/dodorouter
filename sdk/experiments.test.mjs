import {test} from "node:test"
import assert from "node:assert/strict"
import {experienceMetrics, replaySession, evaluatePolicies, replayLive, pcmWav} from "./dodo.mjs"

const trace = {session_id: "story", events: [
  {id:"u", offset_ms:10, name:"ask"},
  {id:"a", offset_ms:50, name:"playback.started", attributes:{audio_id:"a"}},
  {id:"i", offset_ms:80, name:"playback.interrupted", attributes:{audio_id:"a"}},
  {id:"b", offset_ms:200, name:"playback.started", attributes:{audio_id:"b"}},
  {id:"d", offset_ms:240, name:"playback.discarded", attributes:{discarded_words:50}}
]}

test("measure known playback gaps, count explicit repeats and preserve uncertainty", () => {
  const metrics = experienceMetrics(trace.events)
  assert.equal(metrics.longest_silence_ms,120)
  assert.equal(metrics.discarded_words,50)
  assert.equal(metrics.first_playback_ms,50)
  assert.equal(metrics.cost_usd,null)
  const repeated = {offset_ms:10, name:"user.repeated"}
  const request = {name:"request", offset_ms:10, attributes:{cost_usd:0.04}}
  assert.equal(experienceMetrics([request,repeated]).repeated_requests,1)
  assert.equal(experienceMetrics([request,request]).cost_usd,0.08)
  assert.equal(experienceMetrics([request,{name:"request",offset_ms:2}]).cost_usd,null)
  assert.equal(experienceMetrics([{name:"playback.discarded",offset_ms:0}]).discarded_words,null)
  assert.equal(experienceMetrics(trace.events.slice(0,1)).longest_silence_ms,null)
})

test("candidate speech changes the simulated user's next input, then new application output", async () => {
  const result = await replaySession(trace, {
    isInput: e => e.name === "ask", effects:{write: () => "a new ending"},
    application: ({invoke,simulateInput,emit}) => async event => {
      if (event.name === "ask") {
        await invoke("write", {}, answer => simulateInput(120, "followup", {answer}))
      } else {
        emit("next.answer", {basedOn:event.attributes.answer})
      }
    }
  })
  const [ask, done, next, answer] = result.events
  assert.equal(done.cause_id,ask.id)
  assert.equal(next.evidence,"simulated")
  assert.equal(next.offset_ms,done.offset_ms+120)
  assert.equal(next.cause_id,done.id)
  assert.equal(answer.cause_id,next.id)
  assert.equal(answer.attributes.basedOn,"a new ending")
})

test("rank lost responses ahead of latency regressions, report paired sample sizes", async () => {
  const policies = [{name:"slow",isInput:e=>e.name==="ask",application:({session_id,after,emit}) => () => {
    if (session_id !== "missing") after(100,()=>emit("playback.started"))
  }}]
  const [policy] = await evaluatePolicies([trace,{...trace,session_id:"missing"}],policies)
  assert.equal(policy.runs.length,2)
  assert.equal(policy.runs[0].original.session_id,trace.session_id)
  assert.equal(policy.summary.first_playback_ms.pairs,1)
  assert.equal(policy.summary.first_playback_ms.mean_delta,60)
  assert.equal(policy.regressions[0].session_id,"missing")
  assert.equal(policy.regressions[1].delta_ms,60)
})

test("live adapter opens after preload, saves generated audio separately and always closes", async () => {
  const mic = {id:"a", name:"audio.input",status:"saved",track:"microphone",offset_ms:30,duration_ms:20}
  const input = {session_id:"voice",events:[mic,{name:"audio.output",offset_ms:200}]}
  const calls = []
  let clock = 0
  const options = {
    now:()=>clock,sleep:ms=>{clock+=ms},
    readWav:()=>{calls.push("load");return pcmWav(new Uint8Array(640),16000)},
    connect:({audio})=>{
      calls.push("connect")
      return {
        send:({pcm})=>{calls.push(clock);audio(pcm,16000)},
        finish:()=>calls.push("finish"),
        close:()=>calls.push("close")
      }
    },
    writeWav:(file,bytes)=>{assert.equal(bytes.length,684);calls.push(file)}
  }
  const {candidate} = await replayLive(input,options)
  assert.deepEqual(calls,["load","connect",30,"finish","close",candidate.events[1].audio_file])
  assert.equal(candidate.events[1].offset_ms,30)
  assert.equal(candidate.events[1].duration_ms,20)
  assert.equal(candidate.comparison.first_playback_ms.alternative,null)
  assert.equal(candidate.events.length,2)
  await assert.rejects(replayLive(input,{...options,connect:()=>({
    send(){throw new Error("offline")},close(){calls.push("closed")}
  })}),/offline/)
  assert.equal(calls.at(-1),"closed")
})

test("story adapter forwards the changed first answer to synthesis, listener and subsequent writer", async () => {
  const {storyApp,storyEffects} = await import("./examples/story-experiment.mjs")
  const calls = [], saves = []
  const effects = storyEffects({
    writer:{url:"https://example.test/r/story",key:"key1"},
    narrator:{url:"https://example.test/r/voice",key:"key2"},
    sessionId:"new-branch",
    listener: ({text}) => "Where did " + text + " go?",
    save:(file,wav)=>saves.push([file,wav.length]),
    fetch:async (url,options) => {
      calls.push({url,...options,body:JSON.parse(options.body)})
      return url.endsWith("/speech") ? new Response(new Uint8Array(480)) :
        Response.json({choices:[{message:{content:"Fox"}}]})
    }
  })
  const candidate = await replaySession({...trace,events:[{id:"ask",offset_ms:0,attributes:{text:"Story"}}]},
    {effects,isInput:()=>true,application:storyApp,
      overrides:{prefix:"trial",writer:"default",voice:"v",speechModel:"s",bufferMs:0}})
  assert.equal(calls.length,4)
  assert.equal(calls[1].headers.authorization,"Bearer key2")
  assert.equal(calls[1].body.input,"Fox")
  assert.deepEqual(calls[2].body.messages.map(m=>m.content),["Story","Fox","Where did Fox go?"])
  assert.equal(calls[2].headers["x-session-id"],"new-branch")
  assert.deepEqual(saves.map(s=>s[1]),[524,524])
  assert.equal(candidate.events.filter(e=>e.name==="playback.completed").length,2)
})
