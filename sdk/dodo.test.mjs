import {test} from "node:test"
import assert from "node:assert/strict"
import {createClient, replaySession, replayBatch} from "./dodo.mjs"

const trace = {
  session_id: "bedtime",
  duration_ms: 2100,
  events: [
    {id: "one", offset_ms: 50, name: "story.requested", track: "application", attributes: {title: "Fox"}},
    {id: "two", offset_ms: 250, name: "speech.detected", track: "application"},
    {id: "three", offset_ms: 250, name: "playback.interrupted", track: "playback"},
    {id: "four", offset_ms: 1800, name: "playback.started", track: "playback"}
  ]
}

const isInput = event => ["story.requested", "speech.detected"].includes(event.name)

test("event() keeps links top level, timestamps in UTC, and application data in attributes", async () => {
  const calls = []
  const client = createClient({
    router: "story", apiKey: "test-key",
    fetch: async (url, options) => {
      calls.push({url: String(url), ...options})
      return Response.json({accepted: 1})
    }
  })
  const data = {session_id: "bedtime", request_id: "request-a", span_id: "writer", parent_span_id: "root",
    cause_id: "speech", reason: "speech_detected", generated_words: 183, delivered_words: 0}
  const result = await client.event("story.generation.cancelled", data)
  assert.equal(result.accepted, 1)
  assert.equal(calls[0].url, "https://api.dodorouter.com/r/story/v1/events")
  assert.equal(calls[0].method, "POST")
  assert.equal(calls[0].headers.authorization, "Bearer test-key")
  const event = JSON.parse(calls[0].body).events[0]
  assert.equal(event.name, "story.generation.cancelled")
  assert.ok(event.event_id)
  assert.match(event.occurred_at, /Z$/)
  assert.equal(event.cause_id, "speech")
  assert.equal(event.span_id, "writer")
  assert.equal(event.parent_span_id, "root")
  assert.equal(event.request_id, "request-a")
  assert.deepEqual(event.attributes, {reason: "speech_detected", generated_words: 183, delivered_words: 0})
})

test("batch retry preserves identity and time and surfaces failed status", async () => {
  const payloads = []
  const client = createClient({router: "voice", apiKey: "secret", session_id: trace.session_id,
    fetch: async (_, init) => {
      payloads.push(init.body)
      return payloads.length === 1 ? new Response("failure", {status: 503}) : Response.json({duplicates: 2})
    }
  })
  const batch = [client.prepare("audio.delivered", {audio_id: "A"}),client.prepare("playback.started", {audio_id: "A"})]
  await assert.rejects(client.send(batch), /503/)
  assert.deepEqual(await client.send(batch), {duplicates: 2})
  assert.equal(payloads[1], payloads[0])
  assert.equal(batch[0].session_id, trace.session_id)
  assert.notEqual(batch[0].event_id, batch[1].event_id)
  await assert.rejects(client.send([]), /1.*100/)
})

test("clock skips silence, retains event order and puts inputs before timers on ties", async () => {
  const original = structuredClone(trace)
  const result = await replaySession(trace, {isInput, application: ({now, after, emit}) => {
    let cancel
    return event => {
      if (event.name === "story.requested") {
        assert.equal(now(), 50)
        event.attributes.title = "changed"
        cancel = after(200, () => emit("unwanted"))
        after(240, () => emit("playback.started", {position_ms: 0}, {track: "playback"}))
      } else {
        cancel()
        emit("story.generation.cancelled")
      }
    }
  }})
  assert.deepEqual(trace, original)
  assert.deepEqual(result.events.map(e => [e.name, e.offset_ms, e.evidence, e.cause_id]), [
    ["story.requested", 50, "observed", undefined],
    ["speech.detected", 250, "observed", undefined],
    ["story.generation.cancelled", 250, "simulated", "two"],
    ["playback.started", 290, "simulated", "one"]
  ])
  assert.equal(result.events[0].attributes.title, "Fox")
  assert.equal(result.duration_ms, 290)
  assert.deepEqual(result.comparison.first_playback_ms, {observed: 1800, alternative: 290, delta: -1510})
  assert.deepEqual(result.comparison.interruptions, {observed: 1, alternative: 0, delta: -1})
})

test("a fork passes only the observed prefix to the application and excludes old outcomes", async () => {
  const result = await replaySession(trace, {isInput, forkAtMs: 250, application: ({now, history}) => {
    assert.equal(now(), 250)
    assert.deepEqual(history.map(e => e.id), ["one"])
    return event => assert.equal(event.name, "speech.detected")
  }})
  assert.deepEqual(result.events.map(e => e.id), ["one", "two"])
  assert.deepEqual(result.comparison.first_playback_ms, {observed: 1800, alternative: null, delta: null})
})

test("explicit model adapter receives overrides, preserves virtual time and never copies payload to trace", async () => {
  const result = await replaySession(trace, {isInput, overrides: {writer: "candidate"}, effects: {
    async write({model}) {
      assert.equal(model,"candidate")
      return "private result"
    }
  }, application: ({invoke, overrides, emit}) => async event => {
    if (event.id === "one") {
      await invoke("write", {model: overrides.writer, prompt: "private prompt"}, text => {
        assert.equal(text, "private result")
        emit("story.sentence.ready")
      })
    }
  }})
  const effect = result.events.find(e => e.evidence === "recomputed")
  assert.equal(effect.name, "write.completed")
  assert.equal(effect.offset_ms, result.events.find(e => e.name === "story.sentence.ready").offset_ms)
  assert.ok(effect.offset_ms >= 50)
  assert.doesNotMatch(JSON.stringify(result), /private/)
})

test("invalid trace, missing adapters and runaway simulation fail explicitly", async () => {
  const options = {isInput, application: () => () => {}}
  await assert.rejects(replaySession({...trace, truncated: true}, options), /complete/)
  await assert.rejects(replaySession({...trace, next_offset: 20}, options), /complete/)
  await assert.rejects(replaySession(trace, {...options, forkAtMs: -1}), /forkAtMs/)
  await assert.rejects(replaySession(trace, {...options, isInput: undefined}), /isInput/)
  await assert.rejects(replaySession(trace, {...options, application: ({invoke}) => () => invoke("write", {})}), /write/)
  await assert.rejects(replaySession(trace, {...options, maxSteps: 10, application: ({after}) => {
    const run = () => after(0, run)
    return run
  }}), /maxSteps/)
})

test("batch creates independent application state for each trace", async () => {
  const runs = await replayBatch([trace, {...trace, session_id: "other"}], {isInput,
    application: ({emit}) => {
      let count = 0
      return () => emit("input.count", {count: ++count})
    }
  })
  assert.deepEqual(runs.map(r => [r.session_id, r.events.at(-1).attributes.count]), [["bedtime",2], ["other",2]])
})

test("Walkbot changes only the cancellation policy on the same recorded inputs", async () => {
  const {exampleTrace, experiment} = await import("./examples/walkbot.mjs")
  const original = await experiment(exampleTrace, true)
  const alternative = await experiment(exampleTrace, false)
  assert.equal(original.comparison.first_playback_ms.delta, 0)
  assert.equal(alternative.comparison.first_playback_ms.delta, -4000)
  assert.deepEqual(original.events.filter(isInput), alternative.events.filter(isInput))
})

test("cut ongoing pre-fork spans without revealing future results", async () => {
  const request = {name: "request", id: "r", offset_ms: 150, duration_ms: 850, status: "success",
    track: "model", attributes: {output: "not yet generated"}, label: "not yet generated"}
  const result = await replaySession({...trace, events: [...trace.events, request]}, {
    forkAtMs: 250, isInput, application: ({history}) => {
      assert.equal(history.at(-1).status, "in_progress")
      assert.equal(history.at(-1).duration_ms, 100)
      return () => {}
    }
  })
  assert.doesNotMatch(JSON.stringify(result), /not yet generated/)
  assert.equal(result.duration_ms, 250)
})

test("microphone replay paces PCM from the first sample, preserving gaps without playing output", async () => {
  const {replayMicrophone} = await import("./dodo.mjs")
  const clip = {name:"audio.input", track:"microphone", status:"saved", attributes:{timing:"first chunk at router"}}
  const trace = {session_id:"a", events:[
    {...clip,offset_ms:145,id:"b"},
    {...clip,offset_ms:25,id:"a"},
    {...clip,name:"audio.output",track:"model",offset_ms:99,id:"c"}
  ]}
  const wav = Buffer.alloc(44+800)
  wav.write("RIFF"); wav.write("WAVEfmt ",8); wav.writeUInt16LE(1,20)
  wav.writeUInt16LE(1,22); wav.writeUInt32LE(16000,24); wav.writeUInt16LE(16,34)
  wav.write("data",36); wav.writeUInt32LE(800,40)
  let clock = 0
  const frames = []
  const options = {readWav:()=>wav, now:()=>clock, sleep:ms=>{clock+=ms},
    onFrame:({event,pcm,rate})=>{frames.push([event.id,clock,rate,pcm.length]); clock+=2}}
  await replayMicrophone(trace,options)
  assert.deepEqual(frames,[["a",25,16000,640],["a",45,16000,160],["b",145,16000,640],["b",165,16000,160]])
  await assert.rejects(replayMicrophone({...trace,truncated:true},options),/complete/)
  await assert.rejects(replayMicrophone(trace,{...options,readWav:()=>wav.subarray(0,100)}),/WAV/)
  await assert.rejects(replayMicrophone({...trace,events:[{...clip,status:"partial",offset_ms:0}]},options),/partial/)
})
