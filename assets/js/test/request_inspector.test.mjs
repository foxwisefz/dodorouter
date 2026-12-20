import {test} from "node:test"
import assert from "node:assert/strict"
import {requestPath, requestFacts, requestIndex} from "../conversation_timeline.js"

const request = {id:"abc", log_id:"abc", name:"request", status:"fallback", router:"story", label:"model_one", duration_ms:492,
  attributes:{provider:"provider", ttfb_ms:0, first_audio_ms:253, cost_usd:0, detail:"private"}}

test("request evidence keeps zeroes and shows only recorded fields", () => {
  assert.deepEqual(Object.fromEntries(requestFacts(request, 2)), {
    Status:"fallback", Route:"story", Model:"model_one", Provider:"provider", Duration:"492 ms",
    "First audio":"253 ms", "First byte":"0 ms", Attempts:"2", Cost:"$0"
  })
  assert.deepEqual(requestFacts({attributes:{}, duration_ms:0}, 0), [])
})

test("a linked event cannot replace the request it references", () => {
  const index = requestIndex([request, {...request, id:"app:abc", label:"untrusted"}])
  assert.equal(index.get("abc"), request)
})

test("request links preserve investigation scope and focus without forwarding unrelated query fields", () => {
  const loc = new URL("https://example.org/sessions/abc/timeline?application_id=app&router_id=r&first=1&last=2&q=hello+world&request_id=old&extra=private")
  const dest = new URL(requestPath(request.log_id, request.status, loc), loc)
  assert.equal(dest.pathname, "/logs/abc")
  assert.equal(dest.searchParams.get("tab"), "trace")
  assert.equal(dest.searchParams.get("application_id"), "app")
  const back = new URL(dest.searchParams.get("return_to"), loc)
  assert.equal(back.pathname, loc.pathname)
  assert.equal(back.hash, "#conversation-player")
  assert.deepEqual(Object.fromEntries(back.searchParams),{application_id:"app", router_id:"r",first:"1",last:"2",q:"hello world",request_id:"abc"})
})
