---
title: Fork and replay a conversation
navTitle: Conversation replay
description: Measure another model on concurrent requests or run a new application policy against the same timed inputs.
section: Dashboard
order: 11.6
---

# Fork and replay a conversation

When a listener repeats a request during silence, try two experiments. Measure whether another writer produces the answer faster. Then test what your application would do if speech arrived during synthesis.

| Question | Where to start | Evidence |
| --- | --- | --- |
| When did the device start playing? | **Conversations** → open the timeline | Recorded `playback.started` events |
| Would a different writer or prompt reduce latency? | **Fork conversation** | New provider responses, latency and cost |
| What if speech detection stopped cancelling unfinished stories? | **Export trace** and run the JavaScript example below | Simulated application behavior on recorded inputs |

Device playback requires [acknowledgments from your application](/docs/api/events/). If they are missing, the recording alone cannot tell you what reached the listener.

## Compare writing models

1. Open **Conversations**, choose a session and select **Fork conversation**.
2. Select up to ten original text requests. Or scrub to a moment and use **Fork here** to select the next ten text requests starting at or after the playhead. Review the selection before running. You can include multiple routers. Choose a provider key, model ID and, optionally, a replacement system prompt.
3. Choose the history mode and an optional experiment name. Select **Run paid comparison**. Each request sends its recorded messages to that provider and can incur charges.
4. Compare the results. Open the original and replay logs to inspect the actual responses. An unavailable cost stays unknown.

**Independent** is the default. Select a 20-second start window. The first selected request starts at zero. DodoRouter estimates each start from the log timestamp minus its latency and schedules the calls concurrently at those relative offsets. A slow call can overlap another. Each call uses its own original history. One candidate answer never changes the input to the next request. The replay uses a single target and a non-streaming response. Compare total latency with care when the original streamed.

**Stateful** starts with the first selected history and sends each new answer into subsequent turns. Only consecutive plain text chats are supported. Each next history must exactly extend its predecessor with its recorded assistant answer and a new user message. Tool calls and media are unsupported. Later user messages stay fixed. Calls run sequentially without waiting for the original pauses. The 20-second window does not apply. If a reply fails, remaining turns are skipped.

The entire selection must pass validation before dispatch. Exclude replays, voice streams, speech synthesis and incomplete requests. Run a request with missing timing by itself. A 45-second timeout includes scheduled delay. A provider may still charge for an outstanding request after timeout. Check the original log’s linked replays before trying again.

The [MCP](/docs/agent-access/) tool `fork_session` accepts `session_id`, `log_ids`, `provider_key_id`, `model` and optional `system_prompt`, `mode` (`independent` or `stateful`) and `name`. Reopen the returned `experiment_id` with `get_experiment` or find it with `list_experiments`. It requires `logs:read` and `evals:write`. Compare `offset_ms` (planned start) with `dispatched_ms` (actual dispatch relative to the experiment start). The tool returns log IDs and measurements. Reading response text separately requires body access.

## Revisit a run or test several conversations

Open **Experiments → History**. Saved text experiments include measurements and links to logs. Select **Preview replies** inside a saved text experiment to read up to 500 characters from each retained answer side by side. Large or unavailable log bodies have no preview. Each experiment has its own account-only URL. Names default to the model. Reopening a result never sends another request.

Choose **Experiments → New experiment → Change review method → Replay selected requests** and search by router, session ID or session name. Use the checkboxes to select up to ten requests total. Each search returns the latest 100 matches and keeps your previous selections. Review the selected request and conversation counts before running. The same model, prompt and history mode apply to each conversation. Each group validates, runs and saves separately. One rejected group does not prevent charges for others. Keep the tab open. The summary counts faster and slower requests among successful pairs with known latencies.

## Replay one Gemini Live turn

Would a lower thinking level get the first sentence out sooner? Open **Replay one voice turn** on the conversation timeline or call `replay_voice_turn` over [MCP](/docs/agent-access/). Choose an original Gemini Live request with a complete saved 16 kHz microphone clip. Use its log ID from `get_session_timeline` and a Google, OpenAI API or OpenAI Codex connection you own. Each start uses provider quota and may incur charges.

```json
{
  "session_id": "kids-bedtime",
  "log_id": "<original turn UUID>",
  "provider_key_id": "<Google connection UUID>",
  "model": "gemini-3.1-flash-live-preview",
  "thinking_level": "minimal",
  "system_prompt": "Begin the story with a single short sentence.",
  "setup": {
    "generationConfig": {"temperature": 0.5},
    "realtimeInputConfig": {"automaticActivityDetection": {"silenceDurationMs": 350}}
  },
  "tool_mode": "recorded"
}
```

DodoRouter opens a fresh connection and sends only the selected microphone clip. It reconstructs context from up to 100 earlier Gemini Live turns (512 KiB) with the same router, session and end user. This includes available transcripts and completed function exchanges. Check `warnings` for gaps. Private model state, earlier audio and changes to the listener’s behavior cannot be reproduced.

### Compare the same question on OpenAI Realtime

Keep the session and log IDs fixed and run `replay_voice_turn` again. Check that you can send the recording and conversation context to OpenAI before starting.

```json
{
  "session_id": "kids-bedtime",
  "log_id": "<same original turn UUID>",
  "provider_key_id": "<OpenAI API or Codex connection UUID>",
  "model": "gpt-realtime-2.1",
  "voice": "marin",
  "system_prompt": "Begin the story with a single short sentence.",
  "tool_mode": "recorded"
}
```

The destination comes from the connection. For OpenAI Codex, select the existing OAuth connection. DodoRouter refreshes its token when needed and uses the OpenAI Realtime endpoint. Account access can vary. For plan connections compare `list_cost_usd` at API rates instead of the zero marginal cost recorded by DodoRouter. DodoRouter converts 16 kHz microphone audio to 24 kHz, streams it at the original pace, then commits the clip as one question. It translates earlier transcripts, function exchanges, system instructions and function declarations. Gemini generation settings, built-in tools and tool policies do not transfer. Omit `setup` and `thinking_level`. The optional OpenAI `voice` defaults to `marin`.

Use the same tool mode on both runs. Compare the reply WAV, transcript, time to first audio and estimated cost. OpenAI uses the clip boundary while Gemini can use voice activity detection, so timing includes differences in how each provider decides speech has ended. OpenAI input transcription is off. Use the source log for the original question text. The source must be a saved Gemini Live microphone turn. OpenAI Realtime proxy sessions do not save microphone clips.

### Configure Gemini Live

Omit overrides to reuse captured settings. The camelCase `setup` object merges recursively with [saved fields](/docs/api/gemini-live/#routing-and-logs). Lists replace the original list. Replay requests audio and both transcripts. Explicit `system_prompt` wins over setup and an empty string clears instructions. `thinking_level` replaces a recorded budget and accepts `minimal`, `low`, `medium` or `high`. Choose settings supported by the target model.

For `gemini-4-live`, use `minimal` for fast replies or `low`, `medium` or `high` for background reasoning. An initial acknowledgement can arrive before the answer. First audio measures that acknowledgement. Total latency includes the rest of the interaction.

Omit `thinking_level` for `gemini-3.8-live`. For `gemini-3.8-live-extended-thinking`, choose `low`, `medium` or `high`. [Google’s thinking options](https://aistudio.google.com/docs/live-api/capabilities#native-audio-output-thinking) vary by model.

Gemini 3.8 can finish a tool call before speaking. The replay waits for the reply and combines usage across those completions. Inspect `usage_segments` for the individual reports. Check `warnings` for tool output tokens excluded from estimated cost because Google omitted their modality. Missing prices or incomplete usage can leave cost unknown.

### Choose how functions run

- **recorded** uses each saved result from this question once, matching function name and arguments. A changed call fails the run. This is the default.
- **disabled** removes function declarations and calling options.
- **live** lets your MCP client route calls to an experimental backend. Only function declarations are supported. DodoRouter does not reconnect original remote tools. [Download the standalone Elixir helper](/sdk/elixir/dodo_voice_replay.ex) and call `DodoVoiceReplay.run(args, mcp, handler)`. Supply an authenticated MCP function returning `{:ok, map}` with string keys and a handler returning `{:ok, response_map}` for each allowed call.

Poll `get_voice_replay` with the returned `replay_id`. When the status is `waiting_for_tools`, validate each entry in `calls` before executing it. Send one batch to `submit_voice_tool_results` within 30 seconds (64 KiB maximum). Use the current round ID and one response per call.

```json
{
  "replay_id": "<replay UUID>",
  "round_id": "<round UUID>",
  "results": [{"id": "<call ID>", "response": {"story": "A tiny owl woke up."}}]
}
```

Continue polling until `completed` or `failed`. Compare `ttfb_ms` (first audio) and `latency_ms` from microphone start, excluding connection setup. Check `turn_status`, `transcript`, `usage`, `cost_usd` (null when unknown) and `audio` (partial clips are incomplete). Call `get_audio` with the returned `router`, the new `log_id` as `id` and `side: "output"`. Use `get_log` for the recorded event timeline. Generated audio alone cannot establish what played on the device.

## Continuous replay with live tools

Would GPT Realtime handle an interruption while your app searches? Give Gemini Live and GPT Realtime the same recorded microphone track. Each gets one fresh connection, its own history and your application's function declarations. Both hear the next question on schedule, even if the first search is still running. Neither receives the original assistant answers or search results.

[Download the standalone Elixir helper](/sdk/elixir/dodo_voice_replay.ex). Supply an authenticated [MCP client](/docs/agent-access/) that returns decoded string-keyed maps, plus a handler that validates each call and returns `{:ok, response_map}`. Create separate application state for each run. In this example `new_handler` is your factory for those handlers. Both starts use provider quota and may incur charges. Each provider receives the recording, instructions, function definitions and results you send.

```elixir
Code.require_file("dodo_voice_replay.ex")

run = fn model, key ->
  args = %{"session_id" => session_id, "provider_key_id" => key, "model" => model}
  DodoVoiceReplay.run_session(args, mcp, new_handler.(model))
end

with {:ok, google} <- run.("gemini-4-live", google_key_id),
     {:ok, openai} <- run.("gpt-realtime", openai_key_id) do
  DodoVoiceReplay.compare_sessions(google, openai)
end
```


**Full-duplex session replay.** Choose Google `gemini-live-duplex-1` or OpenAI `gpt-live-1.2` in `replay_voice_session` or Elixir `run_session`. Historical and counterfactual modes use the same continuous adapters as live calls. To enable GPT-Live functions supply `"gpt_live_backend": "gpt-6-luna"` explicitly. Delegation is billed separately. GPT-Live replay estimates combine connected time and reported backend tokens. Open the replay timeline for the breakdown and check for provisional or missing charges. Production settings are never inherited. For a control use `tool_mode: "disabled"` through MCP. Use `system_prompt` for instructions and omit `voice`, `thinking_level` and `setup` on these two models. They bill connected time, including silence and tool waits. Digital silence and low-level Duplex startup noise do not advance simulated listener playback or first reply timing. Turn ends are inferred after 900 ms. Overlap alone does not cancel tools or establish an interruption. Usage is a final session snapshot when available. Missing prices mean unknown cost. Single-turn replay uses the turn-based models only.

Each `run_session` starts `replay_voice_session` over MCP. The example runs sequentially. Use a Google connection and an OpenAI API or eligible Codex connection. For the turn-based models in this example, the same prompt and voice overrides as [single-turn replay](#replay-one-gemini-live-turn) apply. The first microphone log supplies the setup. Use a recording with saved function declarations. OpenAI receives translated functions. Built-in tools and original remote connections do not transfer. For a control run without tools, call MCP directly with `tool_mode: "disabled"`.

- **Timing.** Use one listener and microphone router with complete timed 16 kHz Live voice clips, up to 512 original turns and ten minutes. The first clip starts at zero. DodoRouter uses first-chunk arrival times and sample durations, pads gaps with silence, and preserves sample order across overlapping timestamps. Check the warning and compare `recorded_offset_ms` with the scheduled `offset_ms` on microphone events. Ambiguous ordering or shifts over 500 ms stop the run before inference. Interruption signals depend on the model. OpenAI Realtime receives resampled 24 kHz audio.
- **Searches.** The helper polls `get_voice_replay` and submits results with `submit_voice_tool_results`. A round can contain multiple calls. Only one round may be pending, with up to 128 rounds per run. The handler has 25 seconds by default. The server allows 30 seconds and 64 KiB per batch. Interruption can cancel the local handler and invalidate late results. Work already started outside that task may continue. Use isolated, read-only searches where possible.
- **Results.** Compare calls by function name, cancelled calls, interruptions, time to first generated audio and list cost. Retrieve the full snapshot with `get_voice_replay` by `replay_id`. Download the combined generated WAV with `get_audio` using the returned router, log ID and side `output`. Each `first_reply_audio` marker includes a session `offset_ms` and a `wav_offset_ms` into the concatenated output. The WAV includes generated audio interrupted before it could play. The output limit is 32 MiB.
- **Interpretation.** In historical mode, listener speech stays fixed even when a faster model might have changed the next question. OpenAI Realtime history is trimmed on interruption using estimated real-time playback. Actual device playback remains unknown. Use [application events](/docs/api/events/) in a live trial to measure what people heard.

To inspect a completed run, open `voice-replay-<replay_id>` in **Conversations** or pass that session ID to `get_session_timeline`. Replay events use the request start as their time origin. Select **Interruptions** to jump to a speech interruption, then look at **Tools** to see whether it cancelled a search. Microphone bars show the scheduled input intervals. Simulated playback stays separate from device reports.

### Counterfactual listener

Would the listener still say “Just do it!” if speech started sooner? Use the same opening recording and listener rules for both candidates. The listener can repeat the request, ask a different recorded question or stay silent. Each decision happens while the candidate connection is open, so a repeat can interrupt a search or a spoken reply.

Use `get_session_timeline` to find the microphone log IDs. Listen to the clips first. A capture boundary can include trailing silence or more than one utterance. Pass these extra arguments to `DodoVoiceReplay.run_session` or `replay_voice_session` with the same session, model and connection fields as above.

```json
{
  "mode": "counterfactual",
  "listener": {
    "playback_delay_ms": 100,
    "minimum_audio_ms": 250,
    "steps": [
      {
        "patience_ms": 3000,
        "if_waiting": "<repeat microphone log UUID>"
      }
    ]
  }
}
```

The first microphone clip plays at zero. Three seconds after that clip ends, the listener checks how much new candidate speech could have played. In the example, less than 250 ms triggers the repeat. Otherwise the listener stays silent because `if_answered` was omitted. Only selected clips play. Each step uses a fresh count. A missing selected branch ends listener input, including any later steps.

- Add `if_answered` with another saved microphone log ID to ask a follow-up at the decision time, even if the model is still speaking. Add further steps to react to that reply. A clip can be reused.
- Set `after_tool` on a step to a declared function such as `search` to ignore acknowledgements before that tool returns. The result must be sent during that step. The rule checks timing, not whether the answer was correct.
- The simulated player queues generated audio at normal speed after the configured delay. It excludes unplayed audio discarded on interruption. Only new model audio generated after the input clip ends counts. To simulate separate app narration, switch to application playback below. Real device playback remains unknown.
- Use 1–32 steps. Each requires at least one branch and `patience_ms` from 100 to 60,000. Playback delay defaults to 100 ms (0–5,000). The speech threshold defaults to 250 ms (1–10,000). The longest possible path must fit ten minutes.

Inspect `listener_decision` events in the completed timeline. Each shows the chosen branch, simulated audio milliseconds, tool condition and selected log ID or null. `DodoVoiceReplay.compare_sessions` accepts different follow-ups when the opening and rules match. Compare outcomes at several patience settings. A simulated repeat is a hypothesis to check with users.

### Let your app drive the listener

A model can acknowledge a request while your app is still preparing the first sentence. For this experiment, a listener should keep waiting until your simulated player actually starts narration. Set `playback_source` inside the counterfactual listener.

```json
{
  "mode": "counterfactual",
  "listener": {
    "playback_source": "application",
    "minimum_audio_ms": 250,
    "steps": [{"patience_ms": 3000, "if_waiting": "<repeat microphone log UUID>"}]
  }
}
```

With these rules, starting narration 2,600 ms into the wait gives the listener 400 ms of speech by the deadline. The listener stays quiet. If your player interrupts narration after 150 ms, the listener repeats the request. Generated model audio by itself contributes nothing. The default `"model"` source continues to estimate playout from the provider stream.

**Elixir integration.** Give each candidate a separate experimental player process. Pass its PID to the [Elixir helper](/sdk/elixir/dodo_voice_replay.ex). The player receives `{:dodo_playback_window, window}` once per open step. Keep that window with the work started for that step. Send reports from the player's real-time callbacks, including while a search is outstanding.

```elixir
# Run in a worker separate from the simulated player.
DodoVoiceReplay.run_session(args, mcp, handler, playback_pid: player_pid, poll_ms: 50)

# In the player, when simulated narration starts
DodoVoiceReplay.report_playback(mcp, window, "playback.started", "sentence-1")

# Later, when the player cuts it short
DodoVoiceReplay.report_playback(mcp, window, "playback.interrupted", "sentence-1")
```

**Direct MCP.** Poll `get_voice_replay` for `playback_window`. It opens after the microphone clip ends and any `after_tool` condition is met. It includes `step` (starting at 1), `offset_ms`, `deadline_ms` and `active_audio_id`. Call `report_voice_playback` with the current step and replay ID.

```json
{"replay_id":"<replay UUID>","step":1,"name":"playback.started","audio_id":"sentence-1"}
```

- Send `playback.started` once per clip. End it with `playback.completed` or `playback.interrupted`. An active clip counts until stopped or the decision deadline. Use `playback.discarded` for a clip that never started. It contributes zero.
- Only one clip can play at a time. Use up to 128 distinct IDs per step, each 1–128 bytes. A new step resets the count and playback state. Never relabel a late event with the next step.
- The replay worker timestamps each accepted event. Network and polling delays affect the result. Set the polling interval well below the patience threshold. The default SDK interval is 250 ms. No reports means silence, so check for missed windows. The model's playback delay setting adds no delay to app reports.
- Read simulated playback events and the resulting `listener_decision` from the completed timeline. The SDK comparison exposes `first_simulated_playback_ms` separately from actual device playback. No reports are added to the original conversation.

## Replay a voice conversation

Open a complete timeline with saved microphone input. Expand **Replay microphone with Gemini Live**. Choose a Google connection, live model, optional system instructions and end-of-speech silence in milliseconds. Choose **Run paid voice replay** to review the model, microphone clip count and estimated duration. You can cancel here without sending audio.

**Confirm paid replay** loads up to 64 MiB of saved audio and sends the microphone clips to Google through a new Playground session on the first microphone router. Approximate or partial input clips are rejected. Watch the progress bar as recordings load and replay in real time. The browser stays silent until the comparison is ready. Once the final reply arrives, select **B** and press **Play** to hear it.

Use A and B to listen on the same clock. B contains the new model's generated audio. The browser does not run your tools or reproduce device playback. Stop closes the connection and completed calls may still be billed. The comparison is temporary. Use the [application SDK](/docs/application-replay/) to test your own decision logic, simulate a listener, save files and [compare them later](/docs/comparison/).

## Run the Walkbot experiment

In the dashboard, open **Conversations → Try a replay**. Change the time to first sentence and the synthesis delay. Both policies see identical input. Choose **Compare these timelines** to carry both timing settings into the comparison player. This simulation runs locally without sending any model requests.

To run the same experiment with Node.js 20 or newer, use the repository or download the [standalone module](/sdk/dodo.mjs), [policy](/sdk/examples/walkbot-policy.mjs) and [example](/sdk/examples/walkbot.mjs). Save them under `sdk/` and `sdk/examples/` with the same relative paths. There are no package dependencies.

```bash
node sdk/examples/walkbot.mjs
```

This runs an offline example with synthetic events. The first story request arrives at zero. At three seconds the application detects speech. A second request follows at four seconds. The example assumes 2.8 seconds to the first sentence and 0.5 seconds for synthesis.

| Policy | Simulated first playback |
| --- | ---: |
| Cancel work on speech, then restart on the next request | 7.3 s |
| Keep working until playback starts | 3.3 s |

Both runs receive the same repeated request. The second run cannot establish whether a real listener would have repeated it. These timings come from the example’s assumptions. Replace them with measured values and your own application logic.

### Use your own trace

Use a shared session ID for your routers and [application events](/docs/api/events/). Have your backend report `story.requested` when the user requests a story and `speech.detected` when speech begins. Update the example’s event selector if your application uses different names.

Open **Conversations** → your session → **Export trace**. The JSON can contain sensitive text and application attributes. It excludes raw audio files. Run the example against the export.

```bash
node sdk/examples/walkbot.mjs conversation.json
```

For MCP export, use `replay_session` with `logs:read` and `logs:read_bodies`. This reads the timeline without contacting a model. Request each subsequent page with `offset` set to the previous `next_offset`. Concatenate the `events` arrays in order and retain the final `next_offset` of `null`. The SDK rejects traces flagged as truncated or with another page pending.

## Connect your application

Use a fresh application factory per conversation. Select only inputs that remain external to the policy you are changing. For example, if you are testing voice detection itself, supply the original microphone input and compute detection events in your adapter. Selecting the original `speech.detected` decisions would lock in the old detector.

```js
import {readFile} from "node:fs/promises"
import {replaySession} from "./sdk/dodo.mjs"
import {walkbot} from "./sdk/examples/walkbot.mjs"

const trace = JSON.parse(await readFile("conversation.json", "utf8"))
const result = await replaySession(trace, {
  isInput: e => ["story.requested", "speech.detected"].includes(e.name),
  application: walkbot,
  overrides: {writerMs: 2200, synthesisMs: 500, cancelOnSpeech: false}
})
console.table(result.comparison)
```

- **Clock.** Use `now()` and `after(delayMs, callback)` inside the factory. The clock jumps between events without sleeping. Calling the function returned by `after` cancels the timer. At the same millisecond, recorded inputs run in trace order before timers. Each run allows 100,000 inputs and scheduled callbacks by default.
- **Fork point.** Set `forkAtMs` to start partway through a session. Restore your application state from `history` in the factory, including rescheduling any pending work. Spans crossing the cut appear as in progress. The SDK cannot reconstruct arbitrary application state. The Walkbot example starts at zero.
- **Evidence.** The factory returns a function that receives each selected input. `emit(name, attributes, fields)` records a simulated event at the current time and returns its ID. Pass `track`, `span_id`, `parent_span_id` or `cause_id` in the third argument. The output preserves observed inputs. Application decisions after the fork are regenerated.
- **Comparison.** Metrics cover the suffix starting at the fork. Times remain offsets from the session origin. The SDK counts `playback.interrupted` and `playback.discarded` separately. Missing first playback or its delta is `null`. `last_event_ms` includes event durations.
- **Batch.** Call `await replayBatch(traces, options)` with the same options as `replaySession`. It processes one conversation at a time and returns one result per trace.

### Recompute through your own adapter

The SDK sends no requests during replay by itself. Supply functions in `effects` to re-run individual operations. Your own application code and adapters can perform real network calls and incur charges. Use test doubles for actions such as sending notifications or writing production data.

```js
const result = await replaySession(trace, {
  isInput: e => e.name === "story.requested",
  overrides: {writer: "your-candidate-model"},
  effects: {write: yourWriterAdapter},
  application: ({invoke, emit, overrides}) => async event => {
    await invoke("write", {model: overrides.writer, input: event.attributes}, sentence => {
      emit("story.sentence.ready", {characters: sentence.length}, {track: "writing"})
    })
  }
})
```

Implement `yourWriterAdapter` to return a sentence. Always await `invoke`. The SDK measures the adapter’s wall time and schedules its completion at that delay on the virtual clock. It records a recomputed completion marker without copying the input or result into that marker. The subsequent application event is simulated. Adapter calls run serially when awaited in successive handlers. They cannot measure real provider contention or undo a charge after a simulated cancellation. Use the dashboard fork for concurrent provider measurements.

### Try a different live model or voice detector

Use a complete timeline export and download each saved microphone WAV separately via [get_audio](/docs/agent-access/) using the event's router, log ID and side `input`. For example, keep the files in a map keyed by log ID and connect your detector before starting the clock.

```js
import {replayMicrophone} from "./dodo.mjs"

await replayMicrophone(trace, {
  readWav: event => microphoneFiles.get(event.log_id),
  onFrame: ({pcm, rate, offset_ms}) => detector.accept(pcm, rate, offset_ms)
})
```

The helper preloads up to 64 MiB of Dodo WAVs as Node Buffers or Uint8Arrays. It sends 20 ms frames of mono signed little-endian PCM16 to your callback, preserving gaps between clips using the first chunk time at the router. It skips generated audio. Partial clips, approximate timestamps and truncated traces are rejected. Missing recordings cannot be recovered. Keep the callback fast to avoid delays. To test a live model, forward frames to your own test connection and record its responses separately. The original speaker's timing stays fixed even if the new model responds sooner.
