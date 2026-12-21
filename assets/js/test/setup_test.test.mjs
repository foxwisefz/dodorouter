import { test } from "node:test"
import assert from "node:assert/strict"
import { SetupTest } from "../setup_test.js"

function mount(t, codex = false) {
  const el = Object.assign(new EventTarget(), {
    dataset: {slug: "support", codex: String(codex)},
    isConnected: true,
    disabled: false,
  })
  const events = []
  const hook = {el, pushEvent: name => events.push(name)}
  const previous = globalThis.document
  globalThis.document = {getElementById(id) {return id === "setup-router-key" ? {textContent: " temporary "} : null}}
  SetupTest.mounted.call(hook)
  t.after(() => {
    SetupTest.destroyed.call(hook)
    if (previous === undefined) delete globalThis.document
    else globalThis.document = previous
  })
  return {hook, el, events}
}

test("only a click starts the same-origin test and repeat clicks cannot double-send", async t => {
  const request = t.mock.method(globalThis, "fetch", async () => ({ok: true}))
  const {hook, el, events} = mount(t)
  assert.equal(request.mock.callCount(), 0)
  el.dispatchEvent(new Event("click"))
  el.dispatchEvent(new Event("click"))
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(request.mock.callCount(), 1)
  const [path, opts] = request.mock.calls[0].arguments
  assert.equal(path, "/r/support/v1/chat/completions")
  assert.equal(opts.mode, "same-origin")
  assert.equal(opts.redirect, "error")
  assert.equal(opts.credentials, "omit")
  assert.equal(opts.headers.Authorization, "Bearer temporary")
  assert.equal(JSON.parse(opts.body).messages[0].content, "Reply with the word pong.")
  assert.deepEqual(events, [])
  SetupTest.destroyed.call(hook)
  el.dispatchEvent(new Event("click"))
  assert.equal(request.mock.callCount(), 1)
})

test("ChatGPT uses Responses and reports network failure without automatic retries", async t => {
  const request = t.mock.method(globalThis, "fetch", async () => { throw new Error("offline") })
  const {hook, el, events} = mount(t, true)
  await hook.send()
  assert.equal(request.mock.callCount(), 1)
  assert.equal(request.mock.calls[0].arguments[0], "/r/support/v1/responses")
  assert.deepEqual(events, ["test_failed"])
  assert.equal(el.disabled, false)
})

test("subsequent routes require an explicit key and clear it when sent", async t => {
  const request = t.mock.method(globalThis, "fetch", async () => ({ok: true}))
  const {hook, events} = mount(t)
  const field = {value: "", reportValidity: t.mock.fn()}
  globalThis.document.getElementById = id => id === "setup-existing-key" ? field : null
  await hook.send()
  assert.equal(field.reportValidity.mock.callCount(), 1)
  assert.equal(request.mock.callCount(), 0)
  field.value = " application-key "
  await hook.send()
  assert.equal(field.value, "")
  assert.equal(request.mock.calls[0].arguments[1].headers.Authorization, "Bearer application-key")
  assert.deepEqual(events, [])
})
