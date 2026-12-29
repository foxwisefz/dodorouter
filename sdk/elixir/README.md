# Replay a Phoenix application locally

Use Elixir 1.18 or later with built-in JSON. From the repository root run

```sh
elixir sdk/elixir/dodo_replay_test.exs
elixir sdk/elixir/walkbot.exs < sdk/elixir/example.json > comparison.json
```

Open the output in **Conversations → Experiments → Compare timelines**. This synthetic scenario uses fixtures and generates timeline events without audio files or provider charges.

The command reads one JSON object from standard input through EOF and writes one comparison bundle to standard output. Keep diagnostics on standard error. Input fields are `trace` (a complete, unpaginated session), `mode`, optional `overrides` and optional `fixtures`. Output fields are `original` (the trace) and `candidate` (session ID, mode, duration and events). The example defaults to a synthetic owl story if fixtures are omitted.

## Reproduce the interruption

Edit `example.json` between runs. The first question arrives at 0 ms. Writing takes 2,800 ms and synthesis takes another 500 ms. In the example the active job at 3,000 ms is already synthesis. The cancellation policy cancels either pending job.

| Mode | cancel_on_speech | First playback | Follow-up |
| --- | --- | --- | --- |
| deterministic | true | 7,300 ms | Recorded request at 4,000 ms |
| deterministic | false | 3,300 ms | Same recorded request, even after playback starts |
| counterfactual | true | 7,300 ms | Simulated repeat at 4,000 ms |
| counterfactual | false | 3,300 ms | No repeat under this listener model |

Deterministic mode delivers every selected recorded input at its original offset. Counterfactual mode takes only the first selected input. The example models a listener who speaks after `patience_ms` (default 3,000) and repeats 1,000 ms later if still waiting. Playback cancels those pending actions. These assumptions illustrate a hypothesis about listener behavior. They cannot establish how a person would respond.

## Connect your application

Copy `dodo_replay.ex` into the application’s test support code. Call `DodoReplay.run!(request, YourAdapter)` within your project. For an external process, adapt the runner in `walkbot.exs` to call your adapter under `MIX_ENV=test mix run --no-start`.

Implement the three callbacks in `@behaviour DodoReplay`. Delegate decisions to the same Elixir transition function used by your production process. Inject the provided clock and return effect descriptions instead of calling wall clocks, provider clients, real timers or the device. The runner does not intercept arbitrary effects in your code.

- `init(overrides)` returns a fresh application state.
- `input?(event)` chooses external observations. Exclude historical decisions, provider completions and playback outcomes that should be regenerated.
- `handle_event(event, state, clock_ms)` receives string-keyed event maps and returns `{new_state, actions}`. The clock jumps to the next queued event. Recorded inputs win ties, then scheduled work runs in insertion order.

| Action | Behavior |
| --- | --- |
| `{:provider, key, name, input}` | Match a fixture and deliver `name <> ".completed"` with `attributes.output` and `attributes.latency_ms`. A string key also appears in `attributes.key` for concurrent requests. |
| `{:timer, key, delay_ms, name, attrs}` | Deliver an internal event after a virtual delay. |
| `{:simulate, key, delay_ms, name, attrs}` | Deliver a simulated listener event only in counterfactual mode. |
| `{:cancel, key}` | Cancel pending work. Already completed work stays completed. |
| `{:emit, name, track, attrs}` | Append an observation without passing it back into the application. |

Outstanding actions need unique non-nil keys. The driver limits a run to 10,000 scheduled or emitted events, including cancellations of scheduled work, within one virtual day. Keep production event IDs distinct from the generated `replay:` prefix.

Supply a fixture per provider invocation, including cancelled calls. The driver consumes matches in order using exact provider name and input map equality. A missing match raises an error. Changing an input requires a corresponding fixture. The driver does not contact providers.

```json
[
  {"provider":"writer","input":{"topic":"owl"},"latency_ms":2200,"output":{"text":"The owl fell asleep."}},
  {"provider":"synthesis","input":{"text":"The owl fell asleep."},"latency_ms":500,"output":{"duration_ms":2000}}
]
```

Attach that array as `fixtures` in counterfactual mode. At 2,700 ms the new response arrives before the simulated interruption. Deterministic mode still delivers the original speech at 3,000 ms and needs a second pair of fixtures for the next request.

## Replay one Gemini Live question with your experimental backend

Copy `dodo_voice_replay.ex` into your Elixir application. This helper uses your authenticated MCP client with `logs:read`, `logs:read_bodies`, `logs:read_audio` and `evals:write`. It starts a **paid** replay with the saved microphone turn and earlier context. Run the included offline tests with `elixir sdk/elixir/dodo_voice_replay_test.exs`.

Supply two functions. The MCP callback takes a tool name and a string-keyed argument map and returns the decoded result as `{:ok, map}` or `{:error, reason}`. The handler receives one model call and returns `{:ok, response_object}` or `{:error, reason}`. Both run in tasks, so pass an explicit client and an isolated experiment context. Replace the example client and backend functions with your own.

```elixir
mcp = fn tool, args -> MyMCP.call(client, tool, args) end

handler = fn
  %{"name" => "tell_story", "args" => args, "id" => id} ->
    MyExperiment.tell_story(experiment, args, id)
  _ ->
    {:error, :tool_not_enabled}
end

args = %{
  "session_id" => session_id,
  "log_id" => question_log_id,
  "provider_key_id" => google_connection_id,
  "model" => live_model,
  "thinking_level" => "low",
  "system_prompt" => "Answer in one short sentence.",
  "setup" => %{"generationConfig" => %{"temperature" => 0.5}}
}

case DodoVoiceReplay.run(args, mcp, handler) do
  {:ok, result} ->
    audio = mcp.("get_audio", %{"router" => result["router"], "id" => result["log_id"], "side" => "output"})
    {result, audio}

  {:error, {replay_id, reason}} ->
    {reason, mcp.("get_voice_replay", %{"replay_id" => replay_id})}

  {:error, reason} ->
    {:error, reason}
end
```

To compare the same saved Gemini question on OpenAI, use the same `mcp` and `handler`. The new destination receives audio, history, instructions and tool exchanges. This makes another paid call.

```elixir
openai_args =
  args
  |> Map.drop(["setup", "thinking_level"])
  |> Map.merge(%{"provider_key_id" => openai_key_id, "model" => "gpt-realtime-2.1", "voice" => "marin"})

DodoVoiceReplay.run(openai_args, mcp, handler)
```

The helper sets `tool_mode` to `live`. It polls every 250 ms, runs calls in order and submits one complete batch per round ID. Keep the entire batch within 64 KiB. Its 25-second round deadline includes the submission and leaves time for network delay within the server’s 30-second window. The helper stops after 120 seconds overall. To shorten these limits, pass `poll_ms`, `round_ms` or `timeout_ms` as keyword options to `run/4`.

Model calls can change across experiments. Allow only intended actions and validate arguments before passing them to your backend. Disable automatic retries for paid starts and tool submissions. A local timeout cannot undo work already started remotely. Inspect the replay ID before starting a new experiment.

**Full-duplex session replay.** Choose Google `gemini-live-duplex-1` or OpenAI `gpt-live-1.2` in `replay_voice_session` or Elixir `run_session`. Historical and counterfactual modes use the same continuous adapters as live calls. To enable GPT-Live functions supply `"gpt_live_backend": "gpt-6-luna"` explicitly. Delegation is billed separately. Production settings are never inherited. For a control use `tool_mode: "disabled"` through MCP. Use `system_prompt` for instructions and omit `voice`, `thinking_level` and `setup` on these two models. They bill connected time, including silence and tool waits. Digital silence and low-level Duplex startup noise do not advance simulated listener playback or first reply timing. Turn ends are inferred after 900 ms. Overlap alone does not cancel tools or establish an interruption. Usage is a final session snapshot when available. Missing prices mean unknown cost. Single-turn replay uses the turn-based models only.


For example, with a recording that includes function declarations, the following starts one paid GPT-Live replay. Use an isolated handler. The backend model is an explicit choice for this run.

```elixir
args = %{
  "session_id" => session_id,
  "provider_key_id" => openai_key_id,
  "model" => "gpt-live-1.2",
  "gpt_live_backend" => backend_model_id
}

DodoVoiceReplay.run_session(args, mcp, handler)
```

To compare Gemini Duplex, use a Google connection, change the model to `gemini-live-duplex-1`, omit `gpt_live_backend` and start with a fresh handler. Each call starts a new paid session.
