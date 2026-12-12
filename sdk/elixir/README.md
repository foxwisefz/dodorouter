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
