import {test} from "node:test"
import assert from "node:assert/strict"
import {commands, nextRow, contextCommands} from "../commands.js"

test("IDs preserve case and encode delimiters, explicit type wins over UUID defaults", () => {
  const id = "aaaaaaaa-1234-4567-8910-aaaaaaaaaaaa"
  assert.equal(commands("Ab&C", [])[0].path, "/sessions?open=Ab%26C")
  assert.equal(commands(id, [])[0].path, "/logs?request_id=" + id)
  assert.equal(commands("recording: " + id, [])[0].path, "/recordings?open=" + id)
  assert.equal(commands("session:" + id, [])[0].path, "/sessions?open=" + id)
  assert.equal(commands("trace", [{label:"Show trace"}])[0].label, "Show trace")
})

test("keyboard selection follows displayed order without wrapping", () => {
  const rows = ["last", "first"]
  assert.equal(nextRow(rows, null, "j"), "last")
  assert.equal(nextRow(rows, null, "k"), "first")
  assert.equal(nextRow(rows, "last", "j"), "first")
  assert.equal(nextRow(rows, "first", "j"), undefined)
})

test("only available actions are offered and run on selection", () => {
  let opened = false
  const target = {matches: () => false, click: () => { opened = true }}
  const actions = contextCommands({querySelector: selector => selector === "#log-trace-tab" ? target : null})
  assert.deepEqual(actions.map(action => action.label), ["Show request trace"])
  assert.equal(opened, false)
  actions[0].run()
  assert.equal(opened, true)
})
