import {test} from "node:test"
import assert from "node:assert/strict"
import {replayExternal} from "./external.mjs"
import {exampleTrace} from "./examples/walkbot-policy.mjs"

// A tiny process double keeps the Node suite independent of a local BEAM install.
function adapter(body) {
  return {command:process.execPath, args:["-e",`
    let input = ""
    process.stdin.setEncoding("utf8")
    process.stdin.on("data", s => input += s)
    process.stdin.on("end", () => {
      const {trace, mode, overrides, fixtures} = JSON.parse(input)
      const candidate = {session_id:trace.session_id, mode, events:[], comparison:"untrusted"}
      ${body}
    })
  `], mode:"deterministic"}
}

test("local adapter receives fixtures, overrides and literal arguments, and metrics use actual events",async()=>{
  const options = adapter(`
    if (process.argv[1] !== "$HOME" || !overrides.keep || mode !== "counterfactual") process.exit(1)
    candidate.events = [{id:"new",name:"playback.started",offset_ms:fixtures[0].latency_ms}]
    console.log(JSON.stringify({original:trace,candidate}))
  `)
  options.args.push("$HOME")
  const {original,candidate} = await replayExternal(exampleTrace,{
    ...options, mode:"counterfactual", overrides:{keep:true}, fixtures:[{latency_ms:3300}]
  })
  assert.deepEqual(original,exampleTrace)
  assert.deepEqual(candidate.comparison.first_playback_ms,{observed:7300,alternative:3300,delta:-4000})
  assert.equal(candidate.comparison.cost_usd.delta,null)
})

test("rejects partial timelines, invalid event identities and times before launching",async()=>{
  const missing = {command:"no-such-dodo-adapter",mode:"deterministic"}
  await assert.rejects(replayExternal({...exampleTrace,next_offset:2},missing),/complete/)
  await assert.rejects(replayExternal({...exampleTrace,events:[...exampleTrace.events,exampleTrace.events[0]]},missing),/event/)
  await assert.rejects(replayExternal({...exampleTrace,events:[{id:"bad",name:"bad",offset_ms:-1}]},missing),/event/)
  await assert.rejects(replayExternal(exampleTrace,{...missing,mode:"automatic"}),/mode/)
  await assert.rejects(replayExternal(exampleTrace,{...missing,maxBytes:8}),/input/)
  await assert.rejects(replayExternal(exampleTrace,missing),/start/)
})

test("rejects mismatched or spoofed results",async()=>{
  for (const change of [
    'trace.events = []', 'candidate.mode = "counterfactual"', 'candidate.session_id = "other"',
    'candidate.truncated = true', 'candidate.events = [{id:"a",name:"story",offset_ms:1.5}]'
  ]) {
    await assert.rejects(replayExternal(exampleTrace,adapter(change+'; console.log(JSON.stringify({original:trace,candidate}))')),/adapter/i)
  }
})

test("malformed output, errors, timeouts and excessive output fail without exposing private data",async()=>{
  await assert.rejects(replayExternal(exampleTrace,adapter('console.log("private")')),/JSON$/)
  await assert.rejects(replayExternal(exampleTrace,adapter('console.error("private"); process.exit(9)')),e=>e.message.includes("9") && !e.message.includes("private"))
  await assert.rejects(replayExternal(exampleTrace,{...adapter('setTimeout(()=>{},5000)'),timeoutMs:50}),/timed out/)
  await assert.rejects(replayExternal(exampleTrace,{...adapter('console.log("x".repeat(4096))'),maxBytes:2048}),/output/)
})

test("Elixir reference distinguishes frozen follow-ups from changes in listener behavior",async t=>{
  const run = async (mode,cancel_on_speech) => {
    const {candidate} = await replayExternal(exampleTrace,{
      command:"elixir",args:["elixir/walkbot.exs"],cwd:new URL(".", import.meta.url),
      mode,overrides:{cancel_on_speech}
    })
    return candidate
  }
  let frozen
  try {
    frozen = await run("deterministic",false)
  } catch (error) {
    if (error.message === "Could not start adapter") return t.skip("Elixir is unavailable")
    throw error
  }
  assert.equal(frozen.comparison.first_playback_ms.delta,-4000)
  assert.equal(frozen.events.filter(e=>e.name==="story.requested").length,2)
  const cancelled = await run("counterfactual",true)
  const continued = await run("counterfactual",false)
  assert.equal(cancelled.comparison.repeated_requests.alternative,1)
  assert.equal(continued.comparison.repeated_requests.alternative,0)
  assert.equal(continued.events.filter(e=>e.name==="story.requested").length,1)
})
