---
title: Compare experiences in a blind review
navTitle: Blind review
description: Run the same input through different writing and speech stages, compare timing and cost, and rate the resulting audio.
section: Dashboard
order: 11.7
---

# Compare experiences in a blind review

Open [Experiments](https://api.dodorouter.com/experiments/pipelines) to answer a question such as “Does a cast of voices make a better bedtime story, and how much longer does it take to hear the first word?”

Choose **New experiment** to start with real traffic. For a custom chain of model calls or a new prompt, create the experiment through [MCP](/docs/agent-access/) and open its review URL. Existing drafts, results and audio stay available. Running a candidate leaves the router’s production steps and speech connection unchanged. Provider calls can incur charges.

## Try a new model on real stories

> There’s a new Kimi model. Is it better for Walkbot?

Open **Experiments → [New experiment](https://api.dodorouter.com/experiments/pipelines/from-traffic)** or start from a session timeline. Choose the recorded writer and narration you recognize. DodoRouter groups recent writing requests by configuration and follows direct links to speech, including across routers. Matching session IDs alone do not establish which story produced a clip.

**Worth testing** on the application’s Experiments page suggests alternatives from the same provider connection. **Speed** lowers reasoning by one supported level. **Cost** looks for the lowest qualifying output rate without increasing the input rate. **Model** and **Quality** prefer a compatible writer from the same family with a similar output token rate. Quality asks you to judge the answers blind. Automatic writer suggestions preserve an explicit reasoning setting. You can still enter a model manually. Check unverified reasoning levels with the provider.

Pick a goal or enter the new model. Review the suggested examples, provider connections, clip length and estimated spend before running. Expand **Customize examples and candidates** to edit the selected requests, choose different connections, add candidates or override a prompt. The editor carries over your current selection. Select speech for every example or keep all examples text only. Check the new estimate before running. **Reset to suggestions** discards edits.

Each case supplies a real writing prompt and its conversation context. DodoRouter runs the recorded writer again as a control and sends the same input to each challenger. With speech selected, it synthesizes fresh audio using the chosen call’s speech settings. Only include prompts you can send to every selected provider. This measures writing and optional synthesis. Walkbot’s own buffering, tool calls, interruption policy and device playback are outside the test.

**When the writing request has no linked speech**, call `compare_experiences` with `{"action":"discover"}`. Inspect `voices` for the router, speech model, voice and connection. Add `"voice_log_id":"<voices[].id>"` to the estimate and keep it in the approved request. Omit it for text only. The selected settings apply to every take. This choice simulates narration and makes no claim about what actually played. Review the returned `voice` and cost before proceeding.

`trial_from_traffic` also accepts one top-level `voice_log_id` instead of individual `speech_log_id` fields. Reusing a saved trial rechecks the original speech request even after it leaves the recent list. The OAuth grant must still reach both routers.

Automatic comparison groups directly linked speech by router, connection, model, voice and voice settings. It samples one writing request per session, treating each sessionless request separately. Ambiguous narration stays out of the automatic comparison.

Discovery scans up to 250 matching writer logs and 500 related speech logs. Step and connection checks happen inside those windows. Narrow the search by session for older examples. Reusing a saved trial checks the original request IDs and connections again. For custom pipelines, a text stage can supply `history` as a list of messages with a `role` of `user` or `assistant` and string `content`. These precede the current input.

### Run it with an agent

Ask your agent to try a new writer on five recent stories and show you the price first. It can call `compare_experiences` directly with the writer router slug and the exact challenger model ID.

```json
{
  "action": "estimate",
  "router": "walkbot-story",
  "model": "<exact-new-model-id>",
  "count": 5,
  "seconds": 30,
  "max_cost_usd": 3
}
```

If several flows match, use `action: "discover"` and pass the chosen `journey_id` to the estimate. Use `source_model` to filter by the recorded writer. To explore a suggestion, omit `model` and select `goal: "speed"` or `goal: "cost"`. The recorded writer connection remains selected unless you explicitly supply a different `provider_key_id`.

Review the returned `baseline`, `samples`, `proposal`, warnings and maximum estimated cost. Repeat the estimate arguments with `action: "save"` and the returned `estimate_id` for a draft. For paid execution, use `action: "run"`, the same `estimate_id` and `approved: true` only after authorization. If the selected requests or price change, review a fresh estimate. To pin the sample, supply the writer `log_ids` from the proposal.

### Choose individual requests manually

1. Call `list_routers` to find the writer router ID. Use `list_pipeline_sources` with `{"router_id":"<writer-router-id>","limit":10}`. Narrow by `session_id`, `step_id`, `recording_id`, `model` or `log_ids`. Review `sources[].preview` and the optional `speech` matches. Prefer `parent_span` or `parent_request` over `same_session`.
2. Choose representative requests served by the same step. Look up the exact new model and connection ID with `list_eval_targets`. Use the connection ID, never the secret key. The OAuth grant must cover the writing and speech routers.
3. Pass this example to `trial_from_traffic` after replacing the placeholders. Include 1–20 distinct writing requests and 1–5 challengers. The control is automatic. Reviewers can see the trial name and objective, so keep model names out of both.

```json
{
  "action": "estimate",
  "name": "Walkbot bedtime stories",
  "objective": "Get to the first word faster without losing the listener’s preference.",
  "max_cost_usd": 3,
  "seconds": 30,
  "cases": [
    {"writer_log_id": "<first-source-id>", "speech_log_id": "<first-speech-id>"},
    {"writer_log_id": "<second-source-id>", "speech_log_id": "<second-speech-id>"}
  ],
  "candidates": [
    {"name": "New Kimi", "provider_key_id": "<writer-connection-id>", "model": "<exact-kimi-model-id>", "reasoning_effort": "low"}
  ]
}
```

Estimate makes no provider calls. Check the warnings and proposed spend. The example changes reasoning effort too. Omit that override to isolate a model change. Use `"action":"save"` for a draft or `"action":"run"` for a paid run. Reuse a trial with `{"action":"estimate","experiment_id":"<trial-id>"}`. Supply a new `candidates` array to test the next model on those same cases. Use `trial_from_traffic` for these reruns.

### Decide whether to switch

Before committing spend, check **What changes** and **Held fixed**. Open the source requests to verify the examples. Changing both model and reasoning tests the combination. It cannot establish which change caused a difference.

While a trial runs, its progress view shows anonymous samples and recorded stage counts. The counts update as stages are saved. Concurrent writing and synthesis can overlap. Closing the page leaves the trial running. Reopen it from **Experiments**.

During blind review, focus the review panel and press a sample’s letter (A–F) to play or stop its audio. **Esc** stops playback and **←** or **→** switches scenarios. You can skip a pair, return to it, or change a saved preference before revealing. Incomplete scenarios cannot receive votes. Cancelled trials are read-only.

After reveal, read each challenger against the recorded writer. Each wait or cost average includes only scenarios measured on both sides. Wait measures first playable audio for narrated trials and elapsed time for text. A partial comparison, missing votes, a tie or missing measurements can leave the choice unresolved. A preference lead with increased cost or wait is a trade-off. Check promising results on new examples before changing routing.

Play each anonymous take before revealing the model. The player simulates the measured wait for first playable audio, then plays the generated WAV. You can skip the wait. The pause represents the trial’s writing and synthesis latency. It cannot reproduce Walkbot’s own playback queue, interruptions or the listener’s device.

Vote for a take or mark a tie. A paired preference takes priority over individual human scores for the same comparison. When there is no preference vote, the summary compares human scores only if both takes were scored. Ties count as rated pairs. Automated ratings stay separate.

Open the private review URL as the account owner. Listen and score within each scenario before revealing identities. Use `get_pipeline_results` to check for failures and `compare_pipeline_runs` with `reveal: true` to see the summary. Variant 0 is the control. Compare completed counts, mean cost and time to first playable audio. Report wins alongside the number of rated pairs. A single preference is weak evidence. Automated ratings are separate from human judgments.

A routing draft requires a completed trial, an unchanged route and one matching live writer step across all cases. Apply system prompt changes in the application and retest without a prompt override. Only the writer step changes. For a promising challenger, call `preview_routing_change` with its `experiment_id` and `run_id`. Inspect the current and proposed settings, warnings and review URL. From an application, **Review routing change** opens the production diff and paired results. Choose **Apply to production** to publish, then [check impact or review rollback](/docs/routing-changes/). Direct router links open the editable **Live** and **Draft** comparison. Editing the proposed settings makes it a manual change. An experiment, a rating or a preview leaves live routing untouched.

## Three writers, two casts, six samples

Use the MCP storytelling template. Give all writers one story prompt. For each writer, select a connection and enter the model ID. Choose an ElevenLabs connection, a narrator and two character voice IDs from your ElevenLabs account. Custom definitions accept one to eight character voices in the storytelling template. Use the same settings across writers.

Storytelling reserves up to 4,096 output tokens per writer by default to allow for reasoning. Custom text stages default to 800. Set `max_tokens` on a writer to override it. The concurrency limit applies to writing. Each experiment has one speech queue. When the final writer uses Wafer, Google, Moonshot or OpenAI, DodoRouter queues the first complete sentence for synthesis while the writer continues. It queues the remaining text when writing finishes. Other adapters finish writing before synthesis.

Each writer generates one script. Both the single narrator and the cast perform that same script. The voice map assigns speakers to voices. A fresh experiment generates new scripts, so results can differ between reruns.

The following example uses [MCP over OAuth](/docs/agent-access/). Find writer connection IDs with `list_eval_targets` and ElevenLabs IDs in `list_pipeline_experiments.speech_connections`. Replace the placeholders with IDs, never API keys. Check model availability on those connections.

Pass this object to **run_pipeline_experiment** for a paid run. Use **estimate_pipeline_cost** with the same arguments for a preview first.

```json
{
  "router": "walkbot-voice",
  "definition": {
    "name": "The moon’s missing button",
    "template": "storytelling",
    "input": "Write a bedtime story in which a fox and an owl find a button that belongs to the moon.",
    "writers": [
      {"provider_key_id": "<kimi-key-id>", "model": "kimi-k3"},
      {"provider_key_id": "<kimi-key-id>", "model": "kimi-k3.1-pro"},
      {"provider_key_id": "<google-key-id>", "model": "gemini-4-carbon"}
    ],
    "speech": {
      "provider_key_id": "<elevenlabs-key-id>",
      "model": "eleven_flash_v2_5",
      "voice": "<narrator-voice-id>",
      "voices": {"fox": "<fox-voice-id>", "owl": "<owl-voice-id>"},
      "voice_settings": {"stability": 0.47, "similarity_boost": 0.76, "speed": 0.95}
    },
    "seconds": 30,
    "max_cost_usd": 5,
    "concurrency": 2
  }
}
```

The response includes an experiment `id` and an authenticated review `url`. Open the URL while runs are in progress or return later. To save the definition without running it, call `create_pipeline_experiment` instead. Drafts require owned connections. You can fill in missing prices before running by submitting an updated inline definition. To run a saved definition, call `run_pipeline_experiment` with only `{"experiment_id": "<id>"}`. Each rerun has a new ID and leaves earlier results intact.

## Read the comparison

1. Poll `get_pipeline_results` with `experiment_id`. Each run has a stable ID and a blind label. Use `compare_pipeline_runs` for a lighter summary.
2. For a run with `audio: true`, pass `experiment_id` and `run_id` to `get_pipeline_artifact`. It returns a WAV audio content block. Short stories can finish before the clip limit. Character names are case-insensitive and must be distinct. Choose at least one character voice different from the narrator.
3. Listen before revealing model names. Rate the candidates on the review page. An agent can send `rate_pipeline_run` with the same IDs, a `score` from 1 to 5 and an optional `note`. Its rating is marked automated.
4. Set `reveal: true` on the results call to inspect the definition and identify the candidates. Blind review hides model and variation names by default. It cannot prevent a reviewer from recognizing a voice or guessing the model from its output.

### Compare the opening and playback

After revealing the results, compare the bars on the same time scale. A short first segment means the writer produced an opening sentence quickly. The second segment shows how much longer it took to receive playable audio. Compare estimated gaps too. A fast start followed by a long pause can sound worse than a slightly slower opening.

The following fields appear on each streamed run in `get_pipeline_results` and `compare_pipeline_runs`. Times are in milliseconds.

| Field | What it measures |
| --- | --- |
| `first_sentence_ms` | Time from the final writer request until its opening sentence is ready. |
| `first_audio_ms` | Time from that request to the first complete PCM sample at DodoRouter, excluding time in the speech queue. |
| `writer_queue_ms` | Wait for the final writer to start. |
| `speech_queue_ms` | Wait for the first speech request to start after the opening is ready. |
| `duration_ms` | Playable audio in the saved clip. |
| `starvation_ms` | Estimated total silence from running out of audio if playback started with the first sample and no buffer. |
| `elapsed_ms` | Total wall time including queue waits. Writing and synthesis overlap, so adding stage durations can overstate it. |

For example, if a sentence is ready after 400 ms, waits 200 ms for speech and takes another 250 ms to produce PCM, `first_audio_ms` is 650 ms. The first sample actually arrives 850 ms after the writer request.

Earlier results retain their original timings. For sequential runs, first audio includes all preceding stage durations plus the wait for audio during synthesis. Missing measurements appear as dashes. The saved WAV joins audio samples together, so listening to it does not recreate transport stalls. Use [application events](/docs/api/events/) for device playback, interruption and discard measurements.

To model an interruption, set `interrupt_after_ms` on the speech stage (0–60,000 ms from first PCM). For example, `3000` measures the buffer three seconds into playback. The optional `discarded_ms` estimates how much preview audio had arrived but would still be waiting to play. It assumes immediate playback and excludes audio arriving later. This simulation does not cancel synthesis or reduce billing. Actual listening and interruptions require client playback events.

### Compare estimated spend

**Cost** is estimated at list rates. Candidates share identical initial stages. Each candidate’s cost and timing include the shared work. The experiment’s total `cost_usd` counts each execution once, so use that figure for spend. Check the budget against the estimate, including speech characters. Provider invoices can differ, especially on plans or when synthesis stops partway through a request. The budget is an admission check. Calling `cancel_pipeline_experiment` with `experiment_id` stops remaining work. Already dispatched calls can still be billed.

## Define a custom pipeline through MCP

Replace `template`, `writers` and `speech` with `stages` and `variations`. The first stage takes `input`. Each following stage takes the preceding output. This example compares two system prompts on the same model.

```json
{
  "name": "Opening line",
  "input": "A fox finds a button on the moon.",
  "max_cost_usd": 1,
  "concurrency": 2,
  "stages": [
    {"id": "write", "type": "text", "provider_key_id": "<key-id>", "model": "kimi-k3", "max_tokens": 128}
  ],
  "variations": [
    {"name": "Baseline", "overrides": {}},
    {"name": "Question", "overrides": {"write": {"system_prompt": "Open with a question."}}}
  ]
}
```

Use 1–6 ordered stages and 1–12 variations, or 1–6 writers in Storytelling. Choose 1–4 concurrent candidates. Use a positive budget of at most $1,000. Keep the input and system prompts within 16 KiB each. Stage IDs and speaker names start with a letter and allow up to 40 letters, digits, underscores or hyphens.

- A `text` stage accepts `system_prompt`, `reasoning_effort` and `max_tokens` up to 4,096. To cover missing catalog prices, supply positive `usd_per_million_input_tokens` and `usd_per_million_output_tokens`.
- A final `speech` stage accepts the speech settings above, `max_characters` up to 5,000 and `seconds` from 1 to 60. For an unpriced model, supply `usd_per_1000_characters`. Use lines such as `character1: Hello!` to assign voices. The speech stage produces one assembled clip.
- Each variation can change stage settings by stage ID. Select a different provider through its connection ID. Compare like for like by keeping other stages fixed.
