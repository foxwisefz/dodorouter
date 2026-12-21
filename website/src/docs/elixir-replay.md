---
title: Run a Phoenix application replay
navTitle: Elixir replay
description: Capture application events, run an interruption experiment with simulated time in Elixir and compare the results through MCP.
section: Dashboard
order: 11.9
---

# Run a Phoenix application replay

Can a voice application stop speaking while its writer continues? Start with a fixed recording, then test a listener model that reacts to earlier playback. The decision code runs locally in your Elixir application. No JavaScript is required.

## Capture the experience

Use the same `X-Session-Id` on voice, writing and speech requests. Keep the router key on your backend. Download [dodo_events.ex](/sdk/elixir/dodo_events.ex) into your application. Prepare observations when they happen and send them from a worker. For example, in an application using Req, the player reports the following interruption.

```elixir
speech = DodoEvents.prepare("speech.detected")
stop = DodoEvents.prepare("playback.interrupted",
  %{"audio_id" => segment_id, "position_ms" => 1840},
  cause_id: speech["event_id"], request_id: synthesis_request_id)
batch = DodoEvents.batch(session_id, [speech, stop])
Req.post!("https://api.dodorouter.com/r/#{router_slug}/v1/events",
  auth: {:bearer, router_key}, json: batch, redirect: false)
```

Retry the prepared batch with the same IDs. Send up to 100 events per batch. Include `story.requested`, `speech.detected`, actual writer cancellations, and [device playback reports](/docs/api/events/). Link each start to the synthesis request and reuse its audio segment ID through progress and completion. Record `user.repeated` only when observed.

## Run the offline example

Put [the driver](/sdk/elixir/dodo_replay.ex), [sample adapter](/sdk/elixir/walkbot_adapter.ex), [runner](/sdk/elixir/walkbot.exs) and [input](/sdk/elixir/example.json) in one folder. Use Elixir 1.18 or later.

```sh
elixir walkbot.exs < example.json > comparison.json
```

Open the JSON file in the [comparison viewer](https://api.dodorouter.com/experiments?view=compare). The example generates no audio. Its synthetic writer takes 2,800 ms and synthesis takes 500 ms. Speech arrives at 3,000 ms while synthesis is pending. To test an unfinished writer, supply writer and synthesis delays of 3,150 and 150 ms respectively.

| Mode | cancel_on_speech | First playback | Follow-up |
| --- | --- | --- | --- |
| deterministic | true | 7.3 s | Recorded request at 4 s |
| deterministic | false | 3.3 s | Same request at 4 s |
| counterfactual | true | 7.3 s | Simulated repeat at 4 s |
| counterfactual | false | 3.3 s | No simulated repeat |

**Deterministic** keeps every selected recorded input, including a follow-up that may no longer make sense. **Counterfactual** keeps only the first selected input. The sample listener speaks after `patience_ms` (default 3,000) and repeats one second later if still waiting. Earlier playback cancels pending reactions. Vary this assumption before choosing a policy for a real trial.

## Use your own orchestration

Call `DodoReplay.run!(request, YourAdapter)` from your application's test environment. Implement the three callbacks in `@behaviour DodoReplay`. Use `init(overrides)` for fresh state and `input?(event)` to choose external inputs. Delegate `handle_event(event, state, clock_ms)` to the Elixir logic used in production and return `{new_state, actions}`.

- `{:provider, key, "writer", input}` consumes the next fixture matching the provider and exact input. Each fixture has `provider`, `input`, `output` and `latency_ms`. Missing matches fail. Cancellation does not restore a consumed fixture.
- `{:timer, key, delay_ms, name, attributes}` schedules a callback. Recorded inputs win ties. Use `{:cancel, key}` to remove pending work.
- `{:simulate, key, delay_ms, name, attributes}` schedules a counterfactual listener event.
- `{:emit, name, track, attributes}` records a decision.

Supply time, timers and provider operations through these interfaces. The driver cannot intercept arbitrary process messages, wall clocks, network traffic or device side effects. The same inputs and fixtures are repeatable only when the adapter is deterministic.

## Connect an agent

[Export a complete trace through MCP](/docs/agent-access/#investigate-an-application-policy). Pass the merged trace, mode, overrides and fixtures as one JSON document on standard input. Return a single JSON object containing the unchanged `original` and a `candidate` with `session_id`, `mode`, `duration_ms` and `events`. Log to standard error. Use a trusted local executable selected by the application.

For Node 20+ automation, place [external.mjs](/sdk/external.mjs) next to [dodo.mjs](/sdk/dodo.mjs).

```js
import {replayExternal} from "./external.mjs"
const {candidate} = await replayExternal(trace, {
  command: "elixir", args: ["walkbot.exs"],
  mode: "deterministic", overrides: {cancel_on_speech: false}
})
```

The bridge inherits your environment, limits input and output to 16 MiB each and defaults to 30 seconds. Use `save_application_experiment` to score each candidate with the exported `source_digest`. Only aggregate results and experiment metadata are saved. Keep your local bundle to inspect individual simulated events. Use `compare_experiments` for runs on the same source and in the same mode.
