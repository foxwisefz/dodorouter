---
title: Replay application decisions
navTitle: Application replay
description: Fork a voice application with new model answers, speech synthesis and a simulated listener. Compare synchronized audio and evaluate policy changes across conversations.
section: Dashboard
order: 11.7
---

# Replay application decisions

For Phoenix applications, [run existing Elixir code with simulated time](/docs/elixir-replay/).

A different story might prompt a different question. Run the decision logic in your own application, feed each new answer into its next operation, then open both timelines in DodoRouter.

## Listen to an offline example

Use Node.js 20+ and download [the SDK](/sdk/dodo.mjs) to `sdk/dodo.mjs` and [the example](/sdk/examples/story-experiment.mjs) to `sdk/examples/story-experiment.mjs`. Choose a new output directory.

```bash
node sdk/examples/story-experiment.mjs bedtime
```

In the [comparison viewer](https://api.dodorouter.com/experiments?view=compare) under **Open files**, select `bedtime/comparison.json` and all four WAVs together. Start playback and switch between A and B. The example uses different tones for the fox and owl. Both sides are synthetic. The shorter wait on side B comes from changing the simulated playback buffer. The simulated listener asks where the new animal slept, and the second writer call includes that changed question.

## Try a real writer and narrator

The example exports a two-turn application called `storyApp`. Its `storyEffects` adapter calls a [chat router](/docs/api/) and a [speech router](/docs/api/speech/). **Running this version can incur four provider charges**. The automatic second turn uses a simulated listener. Both model calls use the chosen router's configuration. Set the two HTTPS router roots, keys, voice ID, and a fresh experiment session ID in your local environment. Run this as a Node module from the repository root.

```js
import {writeFile} from "node:fs/promises"
import {replaySession} from "./sdk/dodo.mjs"
import {storyApp, storyEffects} from "./sdk/examples/story-experiment.mjs"

const env = process.env
const save = (file, data) => writeFile(file, data, {flag:"wx"})
const original = {session_id:"bedtime-demo", events:[
  {id:"first", offset_ms:0, name:"user.ask", track:"microphone",
    attributes:{text:"Tell me a story about a moon rabbit."}}
]}
const candidate = await replaySession(original, {
  isInput:e => e.id === "first",
  application:storyApp,
  overrides:{prefix:"trial", writer:"default", prompt:"Answer in one short sentence.",
    voice:env.VOICE_ID, speechModel:"eleven_flash_v2_5", bufferMs:150},
  effects:storyEffects({
    writer:{url:env.WRITER_URL, key:env.WRITER_KEY},
    narrator:{url:env.SPEECH_URL, key:env.SPEECH_KEY},
    sessionId:env.EXPERIMENT_SESSION_ID,
    listener:({text}) => text.includes("moon") ? "How did it get there?" : "What happened next?",
    save
  })
})
await save("trial.json", JSON.stringify({original,candidate}))
```

The example waits for each entire synthesis before simulating playback. It writes local WAVs and includes text in the JSON. The starting fixture above has one input and no recorded audio. For a real baseline, substitute a [complete exported timeline](/docs/conversation-replay/), select its first request event and map your application fields to `attributes.text`. Keep credentials and endpoints in your own configuration. Use a new experiment session ID for network calls so the original logs stay distinct.

## Connect your application

Replace `storyApp` with a fresh factory for each run. The [virtual clock](/docs/conversation-replay/#connect-your-application) dispatches selected recorded inputs in order. At a nonzero `forkAtMs`, use `history` to restore your application's state. The supplied story example starts at zero.

- Await `invoke("write", payload, onResult)` to pass a new result into another adapter such as synthesis. The SDK schedules each completion with its measured elapsed time. Simulated cancellation cannot undo a real provider charge.
- Use `simulateInput(delayMs, name, attributes, fields)` to schedule a reply to your input handler with simulated evidence. Its return value cancels the scheduled reply. Exclude superseded recorded utterances in `isInput`. Bound the number of simulated turns in your handler, especially for paid effects.
- Call `emit` to record decisions. For playback, include matching [segment IDs and positions](/docs/api/events/#listen-to-a-device-reconstruction). Use `audio_file` on an `audio.output` event for a local WAV basename. An exported Dodo recording defaults to `<log_id>-input.wav` or `<log_id>-output.wav`.
- To compare runs, write `JSON.stringify({original, candidate})` to disk. Both traces must use the same session ID. Open the JSON and associated WAVs together. Use **Source audio** for generated clips or **Device playback** to inspect acknowledged or simulated playback segments.

## Evaluate policies in batches

```js
import {evaluatePolicies} from "./sdk/dodo.mjs"
import {walkbot} from "./sdk/examples/walkbot-policy.mjs"

const policies = [true, false].map(cancelOnSpeech => ({
  name:cancelOnSpeech ? "Cancel" : "Continue",
  application:walkbot,
  isInput:e => ["story.requested","speech.detected"].includes(e.name),
  overrides:{writerMs:2800, synthesisMs:500, cancelOnSpeech}
}))
for (const report of await evaluatePolicies(traces, policies)) {
  console.table(report.summary)
  console.table(report.regressions.slice(0,5))
}
```

Supply an array of complete traces and the [Walkbot policy](/sdk/examples/walkbot-policy.mjs). Runs execute sequentially. Each report includes `runs` with one comparison bundle per trace. Its mean changes use only paired measurements and include a sample count. Lost playback ranks before slower starts in `regressions`. Missing telemetry can look like lost playback, so inspect the trace.

`experienceMetrics(events, startMs)` counts playback interruptions, discarded segments, and explicit `user.repeated` markers. The longest silence covers the initial wait from the fork and gaps between acknowledged playback segments, excluding trailing time. First playback is an absolute timeline offset. No playback means both times are unknown. A missing `attributes.discarded_words` on a discard or `attributes.cost_usd` on a request makes that total unknown. Counts reflect available instrumentation.

## Replay microphone input over a live connection

Use `replayLive` with your server's live transport. Load [saved microphone WAVs](/docs/conversation-replay/#try-a-different-live-model-or-voice-detector) into a map keyed by log ID. Supply your own `openVoiceSession` to choose a model, configure detection, and wait for setup. This can contact a paid provider.

```js
import {replayLive} from "./sdk/dodo.mjs"
const bundle = await replayLive(original, {
  readWav:e => microphoneFiles.get(e.log_id),
  writeWav:save,
  connect:async ({audio}) => {
    const session = await openVoiceSession({onReply:(pcm, rate) => audio(pcm, rate)})
    return {
      send:({pcm, rate}) => session.sendPCM(pcm, rate),
      finish:() => session.endInputAndDrain(),
      close:() => session.close()
    }
  }
})
await save("live.json", JSON.stringify(bundle))
```

The SDK preloads the microphone, starts its clock after setup and sends original input frames with their recorded gaps. Return mono PCM16 bytes and sample rate to `audio` for each response segment. Each callback creates one WAV at the callback time, so pass audio promptly. The transport must drain final responses with a timeout before `finish` resolves. Output is limited to 64 MiB and 10,000 segments. Live replay keeps recorded user timing fixed and records generated output only. It makes no assumptions about device playback.
