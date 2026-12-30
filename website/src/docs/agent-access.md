---
title: Agent Access (MCP)
navTitle: Agent Access (MCP)
description: Let a coding agent read your router's traffic and benchmark models on it, over MCP with OAuth — no key pasted into a config file.
section: Agent Access
order: 17
---

# Agent access over MCP

For GPT-Live 1.2, use `get_session_timeline` with the session ID. Read `summary.cost_usd` once for the known session estimate. Its `summary.gpt_live` breakdown shows `audio_usd`, `delegation_usd` and `other_usd`. Check `provisional` for an unconfirmed final duration and `delegation_incomplete` for missing token usage or prices. Historical estimates use current rates where log prices are missing.

For individual GPT-Live records, inspect `get_log` with body access. The `gemini_live_to_gpt_live` bridge reports incremental seconds, inferred boundaries and delegated token counts in `response_body.usage`. See [GPT-Live](/docs/api/gemini-live/#switch-to-gpt-live-1-2).

The dashboard groups automated reviews, blind comparisons and replays under **Experiments**. The API keeps its existing tool names. Create custom stage definitions through MCP and open the returned private review URL. [Compare experiences](/docs/pipeline-experiments/) covers both dashboard and agent workflows.

Connect an agent to DodoRouter's **MCP server** to inspect request logs, look up a session's spend or benchmark a candidate model on your traffic. The server is at `/mcp` on your DodoRouter instance. Sign in with OAuth and choose the permissions the agent can use. To send the coding client's own model calls through DodoRouter, configure its proxy connection separately. [Coding client integrations](/docs/integrations/).

## Connect an agent

Use **Copy command** in Experiments or Settings → Connected agents to get the Claude Code command for your instance. For other clients, choose Streamable HTTP with OAuth and use the displayed server URL. To check the connection, ask the agent to list your routers.

For hosted Claude Code connections, run the following command.

```bash
claude mcp add --transport http dodorouter https://api.dodorouter.com/mcp
```

Then use it once (`/mcp` in Claude Code, or just ask it to list your routers). Claude Code opens your browser, you sign in with your usual magic link if you are not already, and a consent screen asks what this agent may do. Approve, and it is connected.

What happened under the hood, in case you are debugging it:

1. The agent discovered the server from `/.well-known/oauth-protected-resource/mcp` and `/.well-known/oauth-authorization-server`.
2. It **registered itself** ([RFC 7591](https://datatracker.ietf.org/doc/html/rfc7591)) — nobody can pre-register a desktop agent, because its loopback callback port is not known until it starts.
3. It sent you to `/oauth/authorize`, which rendered the consent screen against the DodoRouter session you already had.
4. Your approval minted a short-lived access token, audience-bound to this MCP endpoint.

Registering grants nothing on its own. A client gets no token until a signed-in user approves it, and the token it gets carries only the permissions ticked on that screen.

Any MCP client that speaks OAuth works — the endpoint is not Claude Code specific. Point it at the same URL.

### Reconnecting after the OAuth upgrade

An existing access token works until it expires. Earlier refresh tokens lack
the issuer binding now required by DodoRouter. If a refresh returns
`invalid_grant`, reconnect once in your MCP client and approve the desired
routers and permissions again. Restart any sign-in that was open during the
upgrade. New connections can refresh normally with `offline_access`.

Clients must use the method they registered. Hosted clients use
`client_secret_basic` or `client_secret_post`. Desktop clients can register
a loopback HTTP callback with `none` and use PKCE. Explicit web registrations
require HTTPS callbacks. Send OAuth form parameters once each.

### Claude web and desktop

Add a custom connector with URL `https://api.dodorouter.com/mcp`. Choose
**Sign in now** for authentication and **Register automatically** for the OAuth
client. Leave request headers empty. Claude registers its client, then opens
DodoRouter's sign-in and consent flow; no manually supplied client ID or proxy
API key is needed.

DodoRouter supports `client_secret_post` and `client_secret_basic` for hosted
connectors, and `none` with PKCE for public clients such as Claude Code. The
server advertises the same methods it accepts at registration and token exchange.
Claude's **Use Claude's published identity** option requires Client ID Metadata
Documents (CIMD), which this DodoRouter configuration does not enable.

## What you are approving

Review the requested permissions on the consent screen. Clear any permissions the agent doesn't need before approving.

| Permission | What the agent can do |
| --- | --- |
| `logs:read` | Inspect request metadata, token usage, cost, latency and status. |
| `logs:read_bodies` | Read stored prompts and responses with `get_log` when paired with `logs:read`. It also unlocks application event attributes, transcripts and candidate output previews in evaluation results. |
| `logs:read_audio` | Download saved Gemini Live microphone and reply audio or synthesized speech with `get_audio` when paired with `logs:read`. This permission starts unchecked. |
| `evals:read` | List candidate models and prices, and read evaluation setups, scores, rankings and judge feedback. |
| `evals:write` | Create, run, retry and cancel evaluations or run paid model forks. Running or retrying a benchmark calls providers and can incur charges. |

For a spend report, grant `logs:read`. To compare models on a logged request, add `evals:read` and `evals:write`. Grant `logs:read_bodies` when the agent also needs to inspect the text your application sent or received.

These permissions are independent. The tool list names any permission a connected agent still needs.

### Which routers

Below the permissions, the same screen decides **which routers** they apply to. The default is every router your account has — including ones you create later, which is why it is an explicit choice rather than a silent default. Pick *"Only the routers ticked below"* to limit the agent to specific routers: an agent working on one product then cannot read another product's traffic, however its permissions are set.

The limit travels with the connection — reconnecting or refreshing keeps it, and the consent screen shows the previous selection when an agent asks again. Tools answer honestly from inside the limit: `list_routers` shows only what the connection reaches, and a router granted to an agent but later deleted or transferred simply stops being reachable.

## The tools

| Tool | What it does | Needs |
|---|---|---|
| `get_guide` | The full evaluation workflow, in prose. **An agent should read this first.** | — |
| `list_routers` | Reachable routers with their application IDs and names | — |
| `list_logs` | Recent requests, with `evaluable` per row; filters by end user, session, recording, model, provider and time window | `logs:read` |
| `list_conversations` | Search shared session IDs, names and routers with `q`. Optional `filter` accepts `all`, `multiple_routers`, `errors`, `interruptions` or `playback`. Interruptions count app-reported stops, discards and cancellations. Playback counts starts. Check `unpriced_requests` alongside `cost_usd`. | `logs:read` |
| `get_session_timeline` | Ordered cross-router events, source log IDs, timing and cost | `logs:read` (+ `logs:read_bodies` for content) |
| `get_memory_findings` | [Reconnect evidence and memory findings](/docs/api/context-continuity/) by session, free | `logs:read` + `logs:read_bodies` |
| `preview_memory_judge`, `run_memory_judge` | Preview excerpt review, then explicitly approve one paid call | `logs:read` + `logs:read_bodies` + `evals:write` |
| `list_memory_reviews` | Latest 20 results, list costs and human decisions | `logs:read` + `logs:read_bodies` + `evals:read` |
| `get_application_events` | Application events and imported spans | `logs:read` (+ `logs:read_bodies` for attributes) |
| `get_related_requests` | Requests, optionally under one `span_id` | `logs:read` |
| `get_interruption_history` | Voice and playback interruptions, discarded audio and cancellations | `logs:read` (+ `logs:read_bodies` for details) |
| `compare_sessions` | Compare summaries using `session_id` and `other_session_id` | `logs:read` |
| `replay_session` | Export recorded inputs and events for the replay SDK | `logs:read` + `logs:read_bodies` |
| `get_playback_history` | Device delivery and playback reports, including interruption and discard. Positions require body access. | `logs:read` |
| `save_application_experiment` | Score and save a local adapter simulation against the exported source. | `logs:read` + `logs:read_bodies` + `evals:write` |
| `compare_experiments` | Compare two saved application simulations for one source and mode. | `logs:read` |
| `compare_experiences` | Discover linked writing and speech, estimate a comparison and save or run an approved plan | `evals:read` + `logs:read` + `logs:read_bodies` (+ `evals:write` to save or run) |
| `list_pipeline_sources` | Discover eligible writing prompts and related speech requests | `evals:read` + `logs:read` + `logs:read_bodies` |
| `trial_from_traffic` | Estimate a comparison, save a draft or start a paid trial | `evals:read` + `logs:read` + `logs:read_bodies` (+ `evals:write` to save or run) |
| `preview_routing_change` | Reveal a candidate’s proposed change and get a dashboard review link | `evals:read` + `logs:read` + `logs:read_bodies` |
| `list_pipeline_experiments` | Saved pipelines and ElevenLabs connection IDs | `evals:read` + `logs:read` |
| `estimate_pipeline_cost` | Preview an inline definition | `evals:read` + `logs:read` |
| `create_pipeline_experiment`, `run_pipeline_experiment`, `cancel_pipeline_experiment` | Save, execute or stop isolated pipelines | `evals:write` + `logs:read` |
| `get_pipeline_results`, `compare_pipeline_runs` | Inspect candidate outputs or compare summary metrics | `evals:read` + `logs:read` + `logs:read_bodies` |
| `get_pipeline_artifact` | Download one generated WAV | `evals:read` + `logs:read` + `logs:read_audio` |
| `rate_pipeline_run` | Record an automated score | `evals:write` + `logs:read` |
| `list_experiments` | Page through text forks and application simulations, newest first. | `logs:read` |
| `get_experiment` | Read measurements and log IDs by experiment `id`. Requires access to all source routers. | `logs:read` |
| `replay_voice_session` | Paid historical or counterfactual replay of a complete Live voice microphone track on Gemini Live, Duplex, GPT Realtime or GPT-Live with fresh history and live application tools. | `logs:read` + `logs:read_bodies` + `logs:read_audio` + `evals:write` |
| `replay_voice_turn` | Replay a Gemini microphone turn with earlier context on Gemini Live or OpenAI Realtime. Provider charges apply. | `logs:read` + `logs:read_bodies` + `logs:read_audio` + `evals:write` |
| `get_voice_replay` | Read pending function calls or results by `replay_id`. | `logs:read` + `logs:read_bodies` |
| `report_voice_playback` | Report simulated playback to the current listener step in an application-driven voice replay. | `logs:read` + `logs:read_bodies` + `logs:read_audio` + `evals:write` |
| `submit_voice_tool_results` | Answer the current live function round once. | `logs:read` + `logs:read_bodies` + `logs:read_audio` + `evals:write` |
| `fork_session` | Save up to ten text turns on one candidate model. Optional `name` and `mode` (`independent` by default or `stateful`). Provider charges apply. | `logs:read` + `evals:write` |
| `list_opportunities` | Prioritized production signals and suggested blind trials with ready-to-use next calls | `logs:read` (trials also need `logs:read_bodies` and `evals:read`) |
| `list_routing_changes` | Saved routing changes for authorized application routes, including settings before and after each change | `logs:read` |
| `get_routing_change_impact` | Compare equal production traffic windows around one change and open the dashboard review | `logs:read` |
| `list_application_incidents` | Latest eight production incidents across reachable application routers in the last 24 hours | `logs:read` |
| `get_application_incident` | Incident counts, reasons and affected request and session IDs | `logs:read` |
| `list_sessions` | Sessions with per-session cost, tokens and latency | `logs:read` |
| `get_session` | One session's aggregates — "this question cost $1.40" | `logs:read` |
| `get_spend` | Spend grouped by served model or application user over a window | `logs:read` |
| `get_cache_stats` | Prompt-cache hit rate and token volumes over a window | `logs:read` |
| `list_recordings` | Capture windows of real traffic; benchmark one via `create_eval` | `logs:read` |
| `get_recording` | One capture window's aggregates | `logs:read` |
| `get_log` | One request by log ID or its `x-request-id` response header | `logs:read` (+ `logs:read_bodies` for text) |
| `get_audio` | One saved voice or synthesis WAV by log ID or request ID and side | `logs:read` + `logs:read_audio` |
| `list_eval_targets` | Your provider keys × the models each can serve, with list prices and per-key `health` (exclude any key not `"valid"` before planning runs) | `evals:read` |
| `list_evals` | Evaluations created against this router's logs | `evals:read` |
| `get_eval` | Status, per-model rankings and judge feedback. Pass `include: ["runs"]` for individual scores and candidate output previews. | `evals:read` (+ `logs:read_bodies` for previews) |
| `create_eval` | Create an evaluation (optionally start it immediately) | `evals:write` |
| `run_eval` | Run or re-run the whole benchmark | `evals:write` |
| `retry_eval` | Re-run only the runs that failed | `evals:write` |
| `cancel_eval` | Stop a running benchmark; stored answers stay | `evals:write` |
| `send_feedback` | Send feedback about the agent surface to the DodoRouter team | — |

**What should we improve next?** Choose an application ID from `list_routers` and call `list_opportunities` with `{"application_id":"<id>"}`. Only reachable routes contribute. Shared routes include traffic from every application using them. Discovery makes no paid calls and leaves production unchanged.

1. Read `guidance`, then check each opportunity’s `reason`, `evidence` and `decision`. Share the `url` with the developer. A quiet result can mean sparse traffic. If `trial_access` is false, the token can still investigate production signals.
2. Invoke `next_call.tool` with `next_call.arguments` unchanged. For a production signal, compare the matching `list_logs` results with `previous_call` for the preceding 24 hours. If `trial_id` is present, find that trial in the same response and check whether the examples fit the problem. When present, use `impact_call` the same way to check the timing of a routing change. Check traffic mix and coverage before attributing a regression.
3. For a trial, `trial_from_traffic` estimates a blind comparison using pinned requests. Inspect the examples and estimated cost. A cheaper price or shorter reasoning setting is a hypothesis. Only after explicit spending approval, repeat the arguments with `action` set to `run` and an agreed `max_cost_usd`. This requires `evals:write`. Re-estimate if changing the examples or candidates.
4. Poll `get_pipeline_results`, share the blind review, then use `compare_pipeline_runs` with `reveal: true`. Report paired preferences, cost and wait with sample counts. For a promising writer, pass `experiment_id` and the challenger’s `run_id` to `preview_routing_change`. Send the review URL to the owner for a production decision.

To check a routing change, pass an `application_id` from `list_routers` to `list_routing_changes`. Read `changes` newest first, starting at `page` 1 and incrementing while `more` is true. Each page has up to 20 entries. Pass the same `application_id` and a returned `change_id` to `get_routing_change_impact`. Both tools are read-only and restricted to routers the connection can reach in that application.

- `change.before` and `change.after` show the saved settings in route order. `connection_changed_positions` lists zero-based positions present in both snapshots where the connection changed. Older records can have a null after-state. Use `change.url` for dashboard review. Neither tool exposes credentials, key IDs or request bodies.
- `impact.status` reports whether the saved change is live, superseded or unverified. Compare `impact.before` with `impact.after` using `requests` as the denominator for `failed` and `recovered`. Check `timed` for the sample behind `median_wait_ms` (time to first byte on successful or recovered requests) and `priced` for `mean_list_cost_usd`. Missing measurements are unknown.
- Each side covers the same duration, up to 24 hours, bounded by elapsed time and nearby recorded changes. Counts use log time from inclusive `from` to exclusive `to` and include all production traffic on shared routers. Check `notes`, `crossing` and `missing_latency` before drawing conclusions. Requests may span a boundary and traffic mix may change, so these comparisons alone cannot establish cause.

To investigate a delivery problem, call `list_application_incidents` with an `application_id` from `list_routers`. Dodo groups failures and recoveries per router until a gap exceeds ten minutes. A shared router includes all its production calls. Pass the same application ID and the returned `router_id`, `first` and `last` unchanged to `get_application_incident`. Both timestamps are inclusive. The window stays fixed even if another error arrives.

Compare `failed` and `recovered` against `total` requests in that window. A fallback recovered the request. The first attempted provider and model explain where to investigate the issue, while `served_provider` and `served_model` identify the final attempt. The `sessions` count excludes untagged requests. Start with `page` 1 and increment while `more` is true. Each page contains up to 20 affected rows, newest first. Pass the returned `router` slug and a row’s `id` to `get_log` for deeper inspection. Neither incident tool includes bodies or previews.

Each router in `list_routers` includes an `applications` array of `{id, name}` entries. Filter by application ID to find its reachable routers. An empty array means ungrouped. A shared router can appear in multiple applications. Count each router once when combining spend. Membership grants no additional access. Continue passing router slugs to router tools. Cross-router tools can include other reachable routers, so check the returned sources before running a comparison.

The same IDs and slugs let a developer configure [one application proxy URL](/docs/api/application-routes/). The app sends an authorized application key or existing route key directly to the proxy. MCP continues to use OAuth.

To see what one customer spent, send `X-Dodo-User-Id: customer-42` on that customer's proxy requests. Then call `get_spend` with the following arguments on a connection with `logs:read`. Include `router` if the connection reaches multiple routers.

```json
{"group_by": "end_user", "end_user_id": "customer-42", "hours": 24}
```

The result includes request count, tokens, actual cost and list-price cost. Use the same `end_user_id` with `list_logs` to inspect individual requests. An explicit `null` selects unattributed requests. [Proxy request example](/docs/api/#track-usage-by-application-user).

`create_eval` accepts one `request_log_id`, a `request_log_ids` set, or a `recording_id` — with a set, every candidate answers every log and the ranking aggregates across them, so the score answers "on my traffic" rather than "on this one request". A recording is the strongest source: every replayable request captured during the window becomes a source log (evenly sampled across the capture when more than 20 are replayable), so the sample is production traffic nobody hand-picked. It also takes `prompt_variants` to hold the model constant and vary the request: a variant can replace the system prompt, or patch individual messages (`message_patches`) — swap a tool-result for a compressed version, say, and measure whether reasoning survives. Each variant patches the served request, and the ranking carries one row per model × variant under the same judge. For recorded agent traffic, `comparison_mode: "next_action"` turns the benchmark into a per-decision preference test: the judge compares each candidate's proposed next move against what production actually did over the same frozen history.

Most tools take an optional `router` slug. It is optional when your connection reaches exactly one router and required when it reaches several — rather than silently picking one.

Call `get_guide` before starting a benchmark. By default, `create_eval` adds the model that served each source when its key is available. Check the resulting candidates for a baseline, inspect `rubric_feedback`, and use `list_cost_usd` to compare subscription and metered keys. [Walk through a model comparison](/docs/evaluations/).

## Investigate a conversation across routers

Ask an agent to find the last five bedtime conversations and trace the delay between a story request and device playback. It can use `list_conversations` with `{"q":"bedtime","limit":5}`, then `get_session_timeline` with each `session_id`. These tools span the routers you approved. A restricted grant can see a partial view even if every visible event fits on one page.

To [try a new writer on real stories](/docs/pipeline-experiments/#try-a-new-model-on-real-stories), use `compare_experiences` with `action: "estimate"`, a writer router slug and a challenger model. Review the selected requests, settings and price. Repeat with the matching `estimate_id`, `action: "run"` and `approved: true` only after authorization. For writing without linked speech, use `action: "discover"` and explicitly choose a `voice_log_id` from `voices` for synthesis. Omit it for text only. For manual selection call `list_pipeline_sources` and choose writer and optional speech log IDs. Give the grant access to both routers. Use `trial_from_traffic` to estimate before spending, run a blind test and reuse the same cases for later challengers. After review, `preview_routing_change` returns a link for the owner to check the diff. MCP cannot apply that proposal.

Omit the challenger model in `compare_experiences` for a suggestion. Choose `goal: "quality"` or `"model"` for a related writer, `"speed"` to lower reasoning one supported level, or `"cost"` to seek a cheaper output rate with no input rate increase. Suggested writer changes preserve explicit reasoning effort. A suggestion is a hypothesis. Measure it on your examples.

Both `get_pipeline_results` and `compare_pipeline_runs` report `completed_stages` per run while identities remain hidden. After human review, set `reveal: true`. For traffic trials, read each challenger’s `summary[].evidence` against the recorded writer, variant 0.

- `matched` of `expected` cases completed on both sides. `choices` counts explicit preferences including ties. `scores` counts pairs decided by human scores when neither side has a preference vote. Automated ratings never decide a pair.
- `wait`, `elapsed` and `cost` each report the `metric`, measured `pairs`, mean `baseline`, mean `challenger` and `delta` (challenger minus baseline). Only scenarios measured on both sides contribute. Negative changes mean faster or cheaper. Wait uses first playable audio for narration and elapsed time for text. Streamed first audio excludes queue time. Cost is estimated list USD per run. The outer summary means still describe each writer’s completed runs.
- Treat `recommendation` as advice for this sample. `incomplete` flags missing runs, `review` flags missing verdicts, `tie` means equal wins and losses, and `keep` means the recorded writer led. A challenger lead calls for `measure` if wait or cost is missing, `tradeoff` if either rose, and `consider` otherwise. Verify the result on fresh examples before changing routing. Neither results tool changes production.

To [compare three writers and two casts](/docs/pipeline-experiments/), pass an inline definition to `run_pipeline_experiment`. The returned URL opens a blind review. Use `compare_pipeline_runs` to compare first-sentence and first-audio latency, queue waits and estimated playback gaps for streamed samples. This uses separate experiment settings and leaves production routing unchanged.

For [conversation experiments](/docs/conversation-replay/), pass `session_id`, `log_ids`, `provider_key_id`, `model` and optional `system_prompt` to `fork_session`. Independent calls overlap within a 20-second window. Stateful calls carry new answers into consecutive plain text turns. Use the returned `experiment_id` as `id` with `get_experiment` to read results without spending again.

Use `offset` and `limit` for event lists. The default is 50 and the maximum is 100. Continue from `next_offset` until null. A `truncated` trace is incomplete. The timeline shows event names, IDs and times. To inspect transcripts, tool arguments or application attributes, also grant `logs:read_bodies`. Use an event’s router slug and log ID with `get_log` or `get_audio`.

To study a policy change, [export the recording or run a paid model fork](/docs/conversation-replay/). The export contains no audio bytes. No tool can infer device playback from synthesis alone.

### Replay a voice conversation or one Gemini Live question

[Example configuration and Elixir integration](/docs/conversation-replay/#replay-one-gemini-live-turn)

For a completed continuous voice replay, use `voice-replay-<replay_id>` as the session ID for `get_session_timeline`. The replay request starts at zero in a standalone session. Microphone clips retain their durations. `get_interruption_history` includes each `interrupted` marker. Inspect related `tool_cancelled` events on the full timeline. They do not add a second interruption. Simulated playback does not establish device playback.


**Why did a Live call fail?** Filter `list_logs` by `session_id` and look for rows with `call_type: "realtime"`. Both `list_logs` and `get_log` expose an optional `voice` summary with `logs:read`. The first failure on each affected attempt appears in `voice.failures` in routing order. Each entry has a one-based `attempt`, a `stage` (`connect`, `upgrade`, `setup_write`, `provider_ack`, `active_session` or `shutdown`) and a bounded `reason`. Check `http_status` for an upgrade rejection and `close_code` for a WebSocket close. A later attempt can recover, so check the row status too.

For a provider rejection, look for `provider_param` first. It preserves a recognized `error.param` path, such as `session.audio.format.rate`. If missing, the rejected field is unknown. Read `provider_code`, `provider_type` and `provider_status` separately. Each comes from its corresponding error field. Only allowlisted values are retained. Raw messages, parameter values and application-defined paths are omitted.

Check `provider_code_state` before acting on a code. `reported` confirms an explicit code. `absent` means missing or null. `unlisted` means a value was withheld. `legacy` marks older records where `provider_code` could have come from the code, type or status. A missing state gives no evidence about the code.

If `provider_code_state` is `reported` and `provider_code` is `credit_balance_exhausted`, pause retries. Ask the billing owner to restore prepaid credits for the OpenAI API organization behind the affected connection. Wait for the balance to update before retrying. The generic type `invalid_request_error` alone cannot establish this cause.

Read `voice.outcome` independently of `voice.usage`. For example, `outcome: "error"` with `usage: "final"` means the conversation failed and the provider finalized usage. A missing summary or null outcome gives no evidence of completion. Earlier releases cannot reconstruct discarded error codes.

**Did the full-duplex session finish?** For an explicit `dodoEnd`, check `get_log` with body access for `response_body.dodoEnded` on the final record. Read `outcome` (`completed`, `cancelled`, `unconfirmed`, `error` or `timeout`) separately from the audio duration status `usage` (`final`, `provisional` or `unavailable`). A clean WebSocket close alone does not confirm completion. Older clients and abrupt disconnects may lack the event. Preserve partial audio and check device playback separately before recommending a retry.

**Final voice usage.** On GPT-Live and Gemini Duplex, have the application send `{"dodoEnd":true}` and read until the socket closes to preserve buffered output. For Duplex inspect the last `get_log` response for `response_body.usageMetadata.cumulativeUsage.totalAudioSeconds` and use it once. Replay snapshots use the native `total_audio_seconds` field. For GPT-Live add the incremental seconds across logs. A `session_closed` marker records shutdown without another spoken reply. Missing usage means unknown.

**Voice reconnection evidence.** Call `get_log` with body access and inspect `response_body.continuity` for `status` and optional `turns`. A native reconnect (`native_resumed`) confirms reattachment. A transcript restore (`context_sent`) means Dodo sent earlier context to a fresh connection. Neither proves the model recalled a particular fact. An absent field is unknown. A client can explicitly opt into [encrypted transcript checkpoints or Google resumption](https://www.dodorouter.com/docs/api/gemini-live/#keep-context-after-reconnecting). Never request or share the token through MCP.

For a paid microphone-only trial call `replay_voice_session` with the following arguments after confirming permission. Replace the two placeholders with a session containing timed 16 kHz microphone clips and an OpenAI project connection with Live access.

```json
{"session_id":"<session>","provider_key_id":"<connection UUID>","model":"gpt-live-1.2","tool_mode":"disabled"}
```

For Google Duplex choose a Google connection and `gemini-live-duplex-1`. Poll `get_voice_replay` with the returned `replay_id`. Use a whole session for both targets, even when the source contains just one question.

When investigating the original call, inspect `get_log` for `response_body.usage.boundary` on GPT-Live or `response_body.usageMetadata.boundary` on Gemini Duplex. An older `socket_close` log with only usage and a `turn_completed` marker is an accounting entry. Exclude it from spoken turn counts.

**Full-duplex session replay.** Choose Google `gemini-live-duplex-1` or OpenAI `gpt-live-1.2` in `replay_voice_session` or Elixir `run_session`. Historical and counterfactual modes use the same continuous adapters as live calls. To enable GPT-Live functions supply `"gpt_live_backend": "gpt-6-luna"` explicitly. Delegation is billed separately. Production settings are never inherited. For a control use `tool_mode: "disabled"` through MCP. Use `system_prompt` for instructions and omit `voice`, `thinking_level` and `setup` on these two models. They bill connected time, including silence and tool waits. Digital silence and low-level Duplex startup noise do not advance simulated listener playback or first reply timing. Turn ends are inferred after 900 ms. Overlap alone does not cancel tools or establish an interruption. Usage is a final session snapshot when available. Missing prices mean unknown cost. Single-turn replay uses the turn-based models only.

For a paid **continuous** experiment, confirm permission to send the recording, instructions and tool data to each provider. Call `replay_voice_session` once per candidate with the same `session_id`, a matching `provider_key_id` and `model`. Omit `log_id`. Each run starts empty using the first microphone setup and streams up to ten minutes of saved Live voice input from one router and listener. Each candidate generates its own replies and searches. Use a separate experimental backend state per candidate. The default `tool_mode` is `live` and needs function declarations. Choose `disabled` for a control run.

Poll `get_voice_replay` throughout the run, including while searching. In `waiting_for_tools`, validate names and arguments, execute only permitted calls and send the current batch through `submit_voice_tool_results` within 30 seconds. Speech can invalidate a round. Drop old results if the round changes or disappears. Never retry a paid start automatically. In default historical mode check that the `microphone` log IDs and offsets in both timelines match. Compare `tool_call`, `tool_cancelled`, `interrupted`, `first_reply_audio`, transcripts and list cost. Use `get_audio` on each generated log with side `output`. Historical mode fixes listener timing. Generated audio and estimated queued milliseconds do not establish what a listener heard.

For a reactive listener set `mode: "counterfactual"` on `replay_voice_session`. Example listener JSON is `{"steps":[{"patience_ms":3000,"if_waiting":"<repeat microphone log UUID>"}],"minimum_audio_ms":250,"playback_delay_ms":100}`. The first microphone clip plays unconditionally. Each step waits from the end of the last sent clip. If enough newly generated speech could have played, choose `if_answered`. Otherwise use `if_waiting`. Each branch references a saved microphone log in the same session. An omitted branch ends input. Optional `after_tool` counts only speech generated after the named function result was sent during that step. Compare the same opening clip and identical listener rules across providers. Follow-ups may differ. Read `listener_decision` events, including simulated audio duration and chosen clip, from `get_voice_replay`. Report the assumptions and vary patience before recommending a live trial. These are simulated reactions.

When an application controls narration, set `listener.playback_source` to `"application"` in counterfactual mode. Only simulated application playback drives the listener. Model audio and historical device reports contribute zero. Poll `get_voice_replay` for an open `playback_window` even while tools are running. Call `report_voice_playback` with `replay_id`, the window's integer `step`, a unique `audio_id` and `name`. Send `playback.started` when simulated playback begins and `playback.completed` or `playback.interrupted` when it stops. Use `playback.discarded` only for an unstarted clip. Server receipt time determines duration. A start remains active until stopped or the step deadline. Do not submit stale reports against a new step. Missing reports count as silence. Check the simulated events and `listener_decision` on completion before interpreting results.

With approval for a paid call, use `replay_voice_turn` with `session_id`, original `log_id` with complete saved microphone audio, a matching `provider_key_id` and `model`. The chosen provider receives the recording, earlier transcripts, completed tool exchanges, instructions and enabled functions. Confirm the destination before starting.

For an OpenAI comparison, keep the same source IDs and select an OpenAI API or OpenAI Codex OAuth connection with `model: "gpt-realtime-2.1"`. Optionally choose `voice` (default `marin`). Omit `setup` and `thinking_level`. The selected question is sent as audio. Read the original input transcript from the source log. Use the returned `provider`, `model`, `transcript.output`, `ttfb_ms`, `latency_ms` and `cost_usd` to compare replies. Token counts differ across providers. For Codex, use the existing connection ID as `provider_key_id`. Completed results show `provider: openai` and `provider_key_slug: openai-codex`. DodoRouter records plan usage as zero marginal cost. Use `list_cost_usd` for the API price comparison when available. This estimate does not verify provider billing or plan eligibility.

For a Google connection, choose a Gemini Live model. Vary one of `thinking_level`, `system_prompt` or camelCase `setup` at a time. Check warnings about incomplete earlier transcript or function history. The default `tool_mode` of `recorded` consumes exact name and argument matches once. Use `disabled` to remove functions.

Poll `get_voice_replay` with `replay_id`. In `live` mode, handle `waiting_for_tools` with an isolated backend. Validate each call, then send `submit_voice_tool_results` with `replay_id`, current `round_id` and `results` containing one `{id, response}` per call (object responses, 64 KiB total, 30 seconds). Never automatically retry a paid start or an application action.

On completion compare transcript, first audio (`ttfb_ms`), latency, usage and estimated cost. Null cost means unknown. For generated audio call `get_audio` with the returned router, new log ID as `id` and `side: "output"`. Check for partial audio. Device playback still requires application evidence.

For `gemini-4-live`, use `minimal` for fast replies or `low`, `medium` or `high` for background reasoning. An initial acknowledgement can arrive before the answer. First audio measures that acknowledgement. Total latency includes the rest of the interaction.

Omit `thinking_level` for `gemini-3.8-live`. For `gemini-3.8-live-extended-thinking`, choose `low`, `medium` or `high`. [Google’s thinking options](https://aistudio.google.com/docs/live-api/capabilities#native-audio-output-thinking) vary by model.

Gemini 3.8 can finish a tool call before speaking. The replay waits for the reply and combines usage across those completions. Inspect `usage_segments` for the individual reports. Check `warnings` for tool output tokens excluded from estimated cost because Google omitted their modality. Missing prices or incomplete usage can leave cost unknown.

### Investigate an application policy

Use `get_application_events` and `get_playback_history` to identify a failure. Check playback positions and explicit `user.repeated` markers before attributing a repeat to silence. Fetch all pages of `replay_session` with the same `source_digest`. Restart on a digest change. Reject truncated data. Coverage follows the client's router grants.

Run the application's trusted adapter locally. MCP never executes an adapter. In deterministic mode, hold external input times and provider fixtures fixed. Reproduce the baseline before changing one decision. In counterfactual mode, document the simulated listener assumptions and vary them.

Submit `session_id`, `source_digest`, a descriptive `name`, `adapter` revision and `candidate` to `save_application_experiment`. The candidate needs the same session ID, `mode` of `deterministic` or `counterfactual`, and 1–10,000 events with unique IDs, names and whole millisecond offsets within 24 hours. Submit the full session starting at zero. Remove private payloads before submission. Dodo computes aggregate metrics from the supplied events and the recorded source. It cannot verify how the candidate was produced.

Use `get_experiment` with the saved `id` for recorded versus simulated measurements. Use `compare_experiments` with `id` and `other_id` for the same source and mode. Delta is the second simulation minus the first. Report lost playback separately from timed pairs. Rank improvements alongside regressions and present simulated listener behavior as a hypothesis for real-world testing.

[Run the external Elixir example](/docs/elixir-replay/).

Use provider `openai` for live Realtime calls served by API keys or eligible Codex OAuth connections. For plan usage compare `list_cost_usd` where available.

On [bridged voice calls](/docs/api/gemini-live/#switch-to-openai-realtime), filter by provider `openai`. In `get_log`, look for `response_body.bridge: gemini_live_to_openai`, the client’s `request_body.setup` and accumulated OpenAI `response_body.usage`.

For Gemini Live stalls, use `get_log` with `logs:read` and `logs:read_bodies`. [Stream timing](/docs/api/gemini-live/#stream-timing) in `response_body.stream_timing` covers frame arrivals through local socket writes, even with audio capture off. The surrounding log can contain transcripts.

For [native xAI search](/docs/api/responses/#native-xai-search), read `x_posts_fetched` and `x_users_fetched` on timeline request attributes. With `logs:read_bodies`, inspect calls, tool definitions, tool choice and cited URLs. Use `get_log` to inspect the original output, usage and saved stream events. Timeline previews omit xAI request bodies over 64 KiB and responses over 512 KiB.

## Seeing what an agent did

Open **Agent Activity** in the sidebar. Under **Connected agents**, each client shows its call count, when it was last seen and how often it read prompt or response text. **What agents did** lists recent calls and their outcomes. Select **Denied** to investigate a missing permission.

For new tool calls, **Denied** includes missing scopes, inaccessible routers and inactive subscriptions. **Errored** includes invalid arguments and other tool failures. Both can return HTTP 200 with `isError: true`. Older records keep their original outcomes.

## This is not your router's API key

A router's API key sends traffic. It cannot read traffic back, and that is deliberate: if one credential did both, a leaked `.env` would stop being "someone is burning my tokens" and become "someone has every prompt my product ever sent".

So:

- An application or route key on `/mcp` → **401**. Use the OAuth flow.
- An agent connection on `/r/{router}/v1/chat/completions` → **401**. Use an authorized application key or route key.

To test a prompt change on a stored request, supply `prompt_variants` to `create_eval`. To collect a new source request, send it from your application using the router API key.

## Self-hosting

The OAuth server needs **HTTPS**. Both the issuer and the audience must be `https://` URLs — there is no localhost exemption.

`ATTESTO_ISSUER` and `ATTESTO_AUDIENCE` are read at **boot**, not baked into the release — set them wherever you set the app's other runtime environment variables (e.g. `~/dodorouter/.env` on the server) and restart:

```bash
ATTESTO_ISSUER=https://router.example.com
ATTESTO_AUDIENCE=https://router.example.com/mcp
```

If unset, the issuer defaults to `https://` plus the endpoint's own public host (`PHX_HOST`), and the audience defaults to `<issuer>/mcp` — so a correctly configured `PHX_HOST` alone is often enough, and no release needs to be rebuilt just to change these.

**Behind a TLS-terminating reverse proxy** (Caddy, nginx, Traefik), the app itself receives plain HTTP, and the proxy's `X-Forwarded-Proto: https` header is the only evidence a request arrived over TLS. That header is believed only when it comes from a trusted peer — otherwise any plain-HTTP client could claim it. A proxy on the same machine (loopback) is trusted out of the box. A proxy that reaches the app across a network — a Docker bridge, a separate box — must be listed explicitly, as comma-separated IPs or CIDRs:

```bash
ATTESTO_TRUSTED_PROXIES=172.16.0.0/12
```

Get this wrong and every OAuth endpoint answers `400` with *"the request must be made over TLS"*, even though your clients are connecting over HTTPS — registration fails, so no agent can connect at all.

For local development, `mix attesto_phoenix.gen.dev_https` (with [mkcert](https://github.com/FiloSottile/mkcert) installed) generates a locally-trusted certificate and the app serves TLS on port 4443 alongside the plain HTTP dashboard on 4000.

## Troubleshooting

**Claude says "Couldn't register with dodorouter's sign-in service".** Earlier
DodoRouter releases advertised `client_secret_post` but rejected that method
at `/oauth/register`. They also failed to persist issued client secrets in the
field used for token authentication. Update the server, then remove and re-add
the connector using **Sign in now** and **Register automatically**. Re-registering
issues fresh credentials; retrying an old broken registration cannot repair them.
See [OAuth registration troubleshooting](/docs/troubleshooting/#claude-cannot-register-with-dodorouter-s-sign-in-service).

### Cache evidence without prompt access

`get_log` includes `cache_diagnosis` with `logs:read`, even when bodies are withheld. It contains `observation` (`zero_read`, `cache_read`, or `unreported`), `cause`, `confidence`, a human-readable `message`, `first_change` (component and one-based item index where available), and `previous_log_id`. Comparison is session scoped and computed when the row is written. New message appends are normal growth. Full fingerprints are not returned through MCP.

`current` and `previous` report provider/key identity, a router-scoped endpoint hash, resolved serving model, hashed `prompt_cache_key` when present, explicit requested retention, attempt start/end timestamps (Unix milliseconds), and `other_in_flight_router_requests` (other active requests on this DodoRouter node, across the router). `changes` names routing, cache-key, retention, tracked-header, and component differences; `matched_messages` and `previous_message_count` give the unchanged-prefix numerator and denominator. No raw header values, endpoint URLs, or cache-key text are exposed. Header comparison covers `anthropic-beta`, `anthropic-version`, `openai-beta`, `chatgpt-account-id`, `session_id`, `conversation_id`, and `x-session-id`; other headers are not compared. Actual provider shard/expiry are null. The previous request is selected by start time, among completed logs already available when the row is written.

`prefix_changed` is an observed structural difference, not proof of provider causality. Expiry is only likely and a concurrency race only possible. `provider_no_hit` reports zero reads with an unchanged shared prefix; provider eligibility, shard and actual expiry remain unknown. Existing rows without fingerprints return a null diagnosis. Use `list_logs` filtered by `session_id`, then `get_log` for individual explanations. See [cache troubleshooting](/docs/troubleshooting/#why-did-my-prompt-cache-stop-hitting).

**Every tool refuses with "no active subscription".** Hosted service only: the account that owns the connection has no active subscription, so tools list but will not run — the same paywall that makes the proxy answer `402`. The account owner subscribes on their [billing page](/docs/dashboard/#billing); the connection itself is fine and starts working the moment they do. Not applicable to self-hosted instances unless billing was enabled there.

**The agent connects but every tool says "UNAVAILABLE".** It is missing permissions. Reconnect and tick the ones it needs on the consent screen — the tool description names them.

**Every OAuth request fails with "the request must be made over TLS", but the URL is https.** TLS terminates at your reverse proxy, and the app is not trusting that proxy's `X-Forwarded-Proto` header. A loopback proxy is trusted by default; anything else must be listed in `ATTESTO_TRUSTED_PROXIES` — see [Self-hosting](#self-hosting) above. Some MCP SDKs raise the same error on their side when the `WWW-Authenticate` challenge on `/mcp` advertises an `http://` metadata URL — check that header with `curl -si -X POST <base>/mcp`; a current DodoRouter pins it to the configured `https` audience origin.

**`POST /mcp` returns 401 with a `WWW-Authenticate` challenge.** That is the flow working: the challenge points the client at the discovery document so it can start the OAuth exchange. If the client stops there, check that `ATTESTO_ISSUER` matches the URL actually being served.

**The consent screen never appears.** The agent must be able to reach `/oauth/authorize` in a browser on the same host you are signed in to. A mismatch between the issuer and the address you visit means you are signed in to one origin and consenting on another.

**Consent works, then the token exchange returns a 500.** The server has no signing key. Everything up to the callback runs unsigned, so a missing key surfaces only at the final step — set `ATTESTO_SIGNING_KEY_PATH` (see [Self-hosting environment variables](/docs/self-hosting/#environment-variables)) and restart.

**Nothing to evaluate.** `list_logs` only shows requests your router actually served, and only some are replayable — `evaluable` and `not_evaluable_because` say which and why. A request whose stored body was truncated cannot be replayed.

Realtime rows report usage per voice turn and errors during connection setup. Filter `list_logs` by `session_id` and `provider` (`google` for Gemini Live, `openai` for OpenAI Realtime). With `logs:read_bodies`, `get_log` includes the turn’s status, reported usage and any transcript the provider supplied. Read `response_body.transcript.input` for the user’s words and `response_body.transcript.output` for the model’s reply. Each field is optional. OpenAI input transcription can arrive after the turn is logged. The `realtime_session` blocker applies to text evaluations. Use `replay_voice_turn` with a complete saved Gemini microphone clip for voice experiments. [Gemini Live logs](/docs/api/gemini-live/#routing-and-logs) · [OpenAI Realtime logs](/docs/api/realtime/#routing-and-logs).

For OpenAI Realtime, inspect the captured session and response tool settings in the request body. Match function calls and results by call ID in the response body. [Realtime tool logs](/docs/api/realtime/#tools-in-turn-logs).

For Gemini Live and cross-provider voice replays, `get_log` with body access also exposes `response_body.timeline` on turns recorded with event timing. Read its events in order to see when the router forwarded text or tool results, received tool calls, cancellations, transcripts or first reply audio, and observed turn completion. Check `truncation_flags` for `timeline_truncated`. [Timeline fields and limits](/docs/api/gemini-live/#session-timeline).

Read Gemini tool declarations in `request_body.setup.tools` and calling options in `request_body.setup.toolConfig`. To read the system prompt sent at Gemini Live setup, inspect `request_body.setup.systemInstruction.parts[].text` with the same body scope. An empty `setup` means this connection supplied no instruction text. A resumed connection can still have earlier context. A null request body on an older turn means its setup was never captured. [System prompt fields and limits](/docs/api/gemini-live/#system-prompt).

Calls from Routing → Try it are excluded from `list_logs` and production spend. Use `get_log` with the ID from a Playground turn’s log link to inspect that call. [Playground](/docs/dashboard/#playground).

## Give an agent access to Gemini Live recordings

For [ElevenLabs synthesis](/docs/api/speech/), use `get_session_timeline` to compare input characters, reported character cost, format and cancellation status against playback events. Use `get_log` with body access for voice settings and the provider request ID. Speech previews require `pcm_24000`.

1. [Enable audio capture on the Gemini Live connection](/docs/api/gemini-live/#save-audio-for-playback) with participants’ permission. For example, send `X-Dodo-Capture-Audio: output` to save only the model’s replies. MCP cannot turn on recording.
2. Connect or reauthorize the MCP client with `logs:read` and `logs:read_audio`. On the consent screen, tick **Listen to voice recordings, replays and synthesized speech** and choose the routers. If the checkbox is missing, the client needs to request that scope. Refreshing an old grant adds no permissions.
3. Call `get_audio` with the turn’s log ID or request ID. Choose `input` for microphone audio or `output` for Gemini or an [ElevenLabs speech preview](/docs/api/speech/#inspect-a-synthesis). Include the router slug if the grant covers multiple routers.

```json
{"name":"get_audio","arguments":{"router":"support","id":"<turn-log-id>","side":"output"}}
```

The permission covers existing and future saved clips on the chosen routers, including Playground turns. Grant it only to clients you trust to keep copies. Deleting the log removes its stored clips from DodoRouter.

The result includes one MCP audio block with base64 WAV data (`audio/wav`). Your client needs audio support to play or analyze it. Structured metadata includes the log ID, side and status (`saved` or `partial`). Missing recordings return a tool error. Agent Activity records the call.

`logs:read_bodies` is independent. With that permission and `logs:read`, `get_log` can show `response_body.audio_capture` with `saved`, `partial` or `unavailable` for each captured side. The WAV is available only through `get_audio` over MCP.
