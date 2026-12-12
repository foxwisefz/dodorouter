// Node 20+. Choose the executable and its arguments in trusted local code.
// The adapter inherits the caller's environment. Only JSON goes over stdio.
import {spawn} from "node:child_process"
import {isDeepStrictEqual} from "node:util"
import {experienceMetrics} from "./dodo.mjs"

const maxSize = 16 * 1024 * 1024
const text = value => typeof value === "string" && value.trim().length > 0
const millis = value => Number.isSafeInteger(value) && value >= 0 && value <= 86400000

function validate(trace) {
  if (!text(trace?.session_id) || trace.truncated || trace.next_offset != null ||
      !Array.isArray(trace.events) || trace.events.length > 10000 || !millis(trace.duration_ms ?? 0)) {
    throw new TypeError("Adapter requires a complete trace of up to 10,000 events within 24 hours")
  }
  const ids = new Set()
  for (const event of trace.events) {
    if (!text(event?.id) || ids.has(event.id) || !text(event.name) || !millis(event.offset_ms) ||
        !millis(event.duration_ms ?? 0) || !millis(event.offset_ms + (event.duration_ms ?? 0))) {
      throw new TypeError("Adapter events require unique IDs, names and whole millisecond times")
    }
    ids.add(event.id)
  }
}

function run(input, {command, args, cwd, timeoutMs, maxBytes}) {
  return new Promise((resolve, reject) => {
    const child = spawn(command, args, {cwd, shell:false, stdio:["pipe","pipe","ignore"]})
    const chunks = []
    let size = 0
    const timer = setTimeout(() => fail("Adapter timed out"), timeoutMs)

    function fail(message) {
      clearTimeout(timer)
      reject(new Error(message))
      child.stdin.destroy()
      child.stdout.destroy()
      if (child.pid && child.exitCode === null && !child.killed) child.kill("SIGKILL")
    }

    child.once("error", () => fail("Could not start adapter"))
    child.stdin.once("error", () => fail("Could not write adapter input"))
    child.stdout.once("error", () => fail("Could not read adapter output"))
    child.stdout.on("data", chunk => {
      size += chunk.length
      if (size > maxBytes) return fail("Adapter output exceeds byte limit")
      chunks.push(chunk)
    })
    child.once("close", (code,signal) => {
      clearTimeout(timer)
      if (code !== 0) return reject(new Error("Adapter exited with " + (signal ?? code)))
      try {
        resolve(JSON.parse(new TextDecoder("utf-8",{fatal:true}).decode(Buffer.concat(chunks))))
      } catch {
        reject(new Error("Expected adapter output to be one document of UTF-8 JSON"))
      }
    })
    child.stdin.end(input)
  })
}

export async function replayExternal(trace, {
  command, args = [], cwd, mode = "deterministic", overrides = {}, fixtures,
  timeoutMs = 30000, maxBytes = maxSize
} = {}) {
  if (!text(command) || !Array.isArray(args) || args.some(a => typeof a !== "string")) {
    throw new TypeError("Provide a local executable and an array of string arguments")
  }
  if (!["deterministic","counterfactual"].includes(mode)) throw new TypeError("Invalid replay mode")
  if (!Number.isSafeInteger(timeoutMs) || timeoutMs < 1 || timeoutMs > 300000 ||
      !Number.isSafeInteger(maxBytes) || maxBytes < 1 || maxBytes > maxSize) {
    throw new RangeError("Adapter limits must be positive integers up to 300000 ms and 16 MiB")
  }

  validate(trace)
  const input = JSON.stringify({trace,mode,overrides,fixtures})
  if (Buffer.byteLength(input) > maxBytes) throw new RangeError("Adapter input exceeds byte limit")
  const {original,candidate} = await run(input,{command,args,cwd,timeoutMs,maxBytes}) ?? {}
  validate(candidate)
  if (!isDeepStrictEqual(original,JSON.parse(input).trace) || candidate.session_id !== original.session_id ||
      candidate.mode !== mode || (candidate.fork_at_ms ?? 0) !== 0) {
    throw new Error("Adapter changed the original trace, session ID, mode or replay start")
  }

  // Recompute both sides so adapters cannot accidentally compare different windows.
  const recorded = experienceMetrics(original.events)
  const actual = experienceMetrics(candidate.events)
  candidate.comparison = Object.fromEntries(Object.entries(recorded).map(([metric,observed]) => {
    const alternative = actual[metric]
    return [metric,{observed, alternative, delta:observed == null || alternative == null ? null : alternative - observed}]
  }))
  return {original,candidate}
}
