// Run with node sdk/examples/walkbot.mjs [trace.json]. Uses only simulated timers.
import {readFile} from "node:fs/promises"
import {pathToFileURL} from "node:url"
import {exampleTrace, experiment} from "./walkbot-policy.mjs"
export {exampleTrace, experiment, walkbot} from "./walkbot-policy.mjs"

if (process.argv[1] && import.meta.url === pathToFileURL(process.argv[1]).href) {
  const trace = process.argv[2] ? JSON.parse(await readFile(process.argv[2], "utf8")) : exampleTrace
  for (const cancel of [true, false]) {
    const fork = await experiment(trace, cancel)
    console.log(cancel ? "Cancel on speech" : "Keep generating until playback")
    console.table(fork.events.map(({offset_ms, name, evidence}) => ({offset_ms, name, evidence})))
    console.table(fork.comparison)
  }
}
