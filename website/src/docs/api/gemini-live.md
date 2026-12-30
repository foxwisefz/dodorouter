---
title: Live voice
navTitle: Live voice
description: Stream speech and tool calls to Google or OpenAI over one WebSocket.
order: 8.3
---

# Live voice

Connect your backend to `wss://api.dodorouter.com/r/{router_slug}/v1/live` with `Authorization: Bearer <router key>`. For an [application key](/docs/api/application-routes/) use `/a/{application_id}/v1/live` and send `X-Dodo-Route` on upgrade.

**Migrating from the Google URL?** Replace the entire WebSocket path after the route slug with `/v1/live`. The old path has been removed. Keep the Gemini Live JSON messages, session headers and capture preferences. Clients that automatically append Google's service path need a WebSocket transport with an explicit URL.

In **Routing**, select the provider connection and model. Use **Custom…** for an ID missing from the picker. Reconnect without a checkpoint to switch. The first eligible voice step selects the protocol family for setup retries. An established conversation stays on its serving step.

| Model | Connection | Speech timing |
| --- | --- | --- |
| `gemini-live-1`, `gemini-4-live` | Google AI Studio | Native Gemini turns |
| `gemini-live-duplex-1` | Google AI Studio | Continuous, overlapping speech |
| `gpt-realtime-2.1` | OpenAI or eligible Codex | Realtime responses |
| `gpt-live-1.2` | OpenAI project with Live access | Continuous, overlapping speech |

## Gemini Live Duplex 1

Dodo connects to [Google Live Interactions](https://aistudio.google.com/docs/live-api/duplex) with storage disabled. Send continuous 16 kHz mono PCM16, including silence during tool calls. Stream the 24 kHz output to a shallow playback buffer. **Silence counts toward billable time.** Close the socket promptly when finished.

Use text system instructions, audio and function declarations. Return each `toolResponse` with its original call ID and name. Google handles background reasoning. Dodo uses the provider's default voice and timing. Video, text turns, manual VAD and forced function selection are unavailable. On `goAway`, reconnect with the latest valid [resumption handle](#keep-context-after-reconnecting) or start fresh.

Dodo estimates `turnComplete` after a 900 ms gap in active audio and model captions. Duplex frames at or below −54 dBFS RMS do not start or extend a reply. Dodo still forwards every sample. Very quiet speech can fall below this threshold. A pause can split an answer. No native interruption marker is available. In logs, `usageMetadata.cumulativeUsage` is a session snapshot when supplied. Never add snapshots together. A missing price means the cost is unknown.

## Finish a full-duplex call

On Gemini Duplex or GPT-Live, stop sending input and send `{"dodoEnd":true}` once when the conversation ends. Keep reading until Dodo closes the socket. Play any remaining audio in order. Dodo waits up to three seconds for provider completion and closes with 1011 on timeout. Closing the client socket first can cut off buffered audio. For a temporary Duplex disconnect with resumption enabled, omit `dodoEnd`.

After `dodoEnd`, Dodo sends one final message after the remaining decoded audio and before the WebSocket close, provided the client is still connected. Duplicate end requests are ignored. Already decoded frames keep their order even when an error follows them in the same network read.

```json
{"dodoEnded":{"outcome":"completed","usage":"final"}}
```

| `outcome` | What the provider confirmed |
| --- | --- |
| `completed` | Gemini sent `interaction.completed` or OpenAI sent `session.closed`. |
| `cancelled` | Gemini sent `interaction.cancelled`. |
| `unconfirmed` | The connection closed cleanly without a terminal provider event. |
| `error` | A provider or transport error prevented confirmation. |
| `timeout` | The provider did not confirm within three seconds. |

Check `outcome` even on close code 1000. If the event never arrives, treat the result as unconfirmed. Keep audio already received. Only your playback system can confirm what reached the listener.

The separate `usage` field describes audio duration. `final` means the terminal event included it, `provisional` means only an earlier estimate was available, and `unavailable` means there was no usable duration. A final duration does not establish a total cost for delegated tools.

Open the last log in **Conversation → View log** or use MCP `get_log`. Inspect `response_body.dodoEnded` for the result, including when the client disconnected before the provider acknowledged the end. For Duplex, read `response_body.usageMetadata.cumulativeUsage.totalAudioSeconds` once from the final report. GPT-Live reports incremental `response_body.usage.seconds`. Include the final entry in the sum. Missing duration means unknown usage.

## Keep context after reconnecting

Choose the recovery method before the first call. Use the same router, a stable `X-Session-ID` (or the route's configured session header) and the same `X-Dodo-User-Id` across connections. A session ID groups logs. It never loads earlier messages by itself.

### Resume a Google session

Set `"sessionResumption": {}` in `setup` and keep the latest `sessionResumptionUpdate.newHandle` on your backend. After a disconnect reconnect with `"sessionResumption": {"handle":"<opaque value>"}`. Dodo pins the reconnect to the original model and connection. Never send provider-issued handles directly.

For **Gemini Live Duplex 1**, enabling resumption makes a socket close detach the interaction. Send `{"dodoEnd":true}` before closing to end it permanently. [Google expires idle or detached Duplex interactions after 60 seconds](https://aistudio.google.com/docs/live-api/live-interactions). Reconnect promptly with the same setup and tool declarations. The provider keeps its original configuration. A successful reattach reports `native_resumed`. It cannot prove the provider retained every turn. Do not depend on an outstanding tool round surviving a disconnect. Without resumption enabled, closing completes the interaction.

### Restore recent transcript context on any model

To recover even if the provider session is gone, opt in on the first connection. You can also enable Google resumption in that setup. Transcription can incur provider charges.

```json
{"setup":{"model":"models/default","inputAudioTranscription":{},"outputAudioTranscription":{},"dodoContinuity":{"mode":"checkpoint"}}}
```

Keep the latest `dodoContinuity.checkpoint` from a completed turn. Treat it as a credential. The encrypted token contains up to ten recent transcript turns (12 KiB total) and expires after one hour. It excludes interrupted model text, audio, tool results and in-flight work. Missing, truncated or oversized transcripts can produce `turn_omitted`. Keep the last usable token in that case.

To open a **fresh session**, resend your normal instructions, tools and audio settings, omit the native handle and replace the continuity field as follows.

```json
{"dodoContinuity":{"mode":"restore","checkpoint":"<opaque value>"}}
```

Dodo sends the transcript to the selected provider before returning `setupComplete`. This can move conversation text across providers if you change the route. No automatic fallback occurs on a rejected checkpoint. Check close code 1008 for missing, expired or mismatched credentials. To deliberately start over, omit the checkpoint and any native handle.

Inspect `dodoContinuity.status` on the setup response or open the turn log's **Conversation** tab. `context_sent` means Dodo supplied the transcript to a fresh connection. It does not guarantee the model used it. `fresh` means no context was supplied by Dodo. `native_resumed` means a provider reattachment was accepted. These describe the connection, not the client's playback or the application's durable memory.

## Switch to GPT-Live 1.2

Keep your `/v1/live` URL, authentication, session ID and audio capture preferences. In **Routing** choose an OpenAI project connection with Live access and enter `gpt-live-1.2`. Review the change and reconnect. Codex OAuth can attempt the same handshake, but access is unverified. Test the model in **Playground** before changing production. OpenAI bills audio by connected time, including silence, at [the Live session rate](https://developers.openai.com/api/docs/models/gpt-live-1.2).

For functions, first open **Edit → GPT-Live tool backend** on the route. Enter a Responses model ID such as `gpt-6-luna` and save. OpenAI bills delegated work separately on the same connection. No backend is selected automatically. Without one, a setup requesting function calls closes with 1008 before dialing GPT-Live. Audio alone requires no backend. Dodo passes your instructions and function schemas to the delegated backend, returns Gemini `toolCall` messages and matches each `toolResponse` by ID. Your application authorizes and executes the functions. Stopping speech does not cancel delegated work.

Stream continuous mono PCM16 at 16 or 24 kHz, including silence. Output uses Marin at 24 kHz. Dodo maps transcript deltas and treats text messages as context, without forcing speech. Keep context appends under 500 tokens. GPT-Live controls speech timing. Manual turn triggers, Gemini VAD settings, provider resumption, video and native OpenAI Live clients are unsupported.

[GPT-Live has no per-response end signal](https://developers.openai.com/api/docs/guides/live-migration). Dodo sends a compatibility `turnComplete` after 900 ms without nonzero output audio or model captions. A long pause can split one answer. Track playback and interruptions in your application. Check `response_body.usage.boundary` for `output_gap` or `socket_close`. Seconds are incremental, and a final accounting record may contain no speech. A missing final usage event leaves totals provisional. The timeline adds the cost of reported `backend_tokens` to connected time, including tool work on records with zero new seconds. Cached inputs use the cache rate when reported. Older counts without cache details use the regular input rate. Missing rates leave a partial estimate. Use [continuous replay](/docs/conversation-replay/#continuous-replay-with-live-tools) for GPT-Live and Duplex. Single-turn replay is unavailable on both.

## Switch to OpenAI Realtime

Keep the same `/v1/live` URL, router key and client messages. In **Primary model and fallbacks**, put an OpenAI API key or eligible OpenAI Codex OAuth connection with `gpt-realtime-2.1` ahead of Google Live steps, then open a fresh connection. To switch back, put `gemini-4-live` first and reconnect. The model in the setup message is a placeholder.

**Check the order before sending audio.** On a fresh connection the first eligible voice step determines which provider receives instructions, speech and tool data. Setup retries stay within that provider. A connected call stays on one step. The [native OpenAI endpoint](/docs/api/realtime/) continues to select only OpenAI steps.

DodoRouter waits for OpenAI to accept the session before returning `setupComplete`. The bridge supports the following Gemini Live features.

- Use audio output, text instructions and function declarations. An OpenAI voice name such as `cedar` in `prebuiltVoiceConfig.voiceName` selects that voice. Google voices such as Kore use `marin`.
- Stream mono PCM16 at 16 or 24 kHz. The bridge resamples 16 kHz input continuously and returns `audio/pcm;rate=24000`. Inject text context through `clientContent` with `turnComplete: false` to avoid requesting a response.
- Automatic speech detection sends `voiceActivity` start and end events with microphone offsets, even during external playback. Handle `serverContent.interrupted` and `toolCallCancellation` to stop local playback and work. For manual detection, disable automatic activity detection and send `activityStart` and `activityEnd`.
- Match function responses by ID. The bridge accepts microphone audio while tools run. It waits for final results from the batch before continuing. `WHEN_IDLE` waits for model generation, without visibility into device playback. A fully `SILENT` batch ends the turn without requesting speech. Intermediate `willContinue` updates leave the call pending until its final result. Late cancelled results are ignored.
- Output transcripts stream with audio. Request `inputAudioTranscription: {}` to enable [OpenAI input transcription](https://developers.openai.com/api/docs/guides/realtime-transcription), which can finish late and incur separate charges. Turn cost uses available Realtime response usage and catalog pricing. Check `response_body.usage` for OpenAI counts across tool rounds and `usageMetadata` for Gemini-compatible totals.

**Limits.** Google-specific thinking, generation controls, speech sensitivity, context compression and native Google resumption do not transfer. [Dodo transcript checkpoints](#restore-recent-transcript-context-on-any-model) work across providers. Built-in Google tools, remote tool servers, video and manual detection combined with `NO_INTERRUPTION` are unsupported. Function calls are delivered after OpenAI finishes the response. Device playback progress is unknown, so interrupted history can include audio the listener missed.

An empty `sessionResumption` is accepted. A valid Google checkpoint still targets its original configured Google key and model. Omit the handle to start on GPT. If resumption fails with a top-level error, clear the handle and reconnect with the context you want to restore. Reusing a session ID groups logs only.

## Send speech and save the reply

Install `python -m pip install websocket-client`. Set `DODO_ROUTER_API_KEY` and `DODO_LIVE_URL` to your router key and full WebSocket URL. This example streams up to 12 seconds of a mono 16 kHz PCM16 question, padding with silence, and saves the received audio through shutdown. It opens a billable connection. Choose a model with voice activity detection or continuous audio.

```python
import base64, json, os, threading, time, wave
from contextlib import closing
from websocket import create_connection, WebSocketTimeoutException

headers = {"Authorization": "Bearer " + os.environ["DODO_ROUTER_API_KEY"]}
with closing(create_connection(os.environ["DODO_LIVE_URL"], header=headers, timeout=10)) as ws:
    ws.send(json.dumps({"setup": {"model": "models/default",
        "generationConfig": {"responseModalities": ["AUDIO"]}}}))
    if "setupComplete" not in json.loads(ws.recv()):
        raise RuntimeError("Live setup failed")
    with wave.open("input.wav", "rb") as clip:
        if clip.getparams()[:3] != (1, 2, 16000):
            raise ValueError("Use mono 16 kHz PCM16")
        audio = clip.readframes(12 * 16000)
    start = time.monotonic()
    def send_audio():
        for i in range(120):
            time.sleep(max(0, start + i / 10 - time.monotonic()))
            chunk = audio[i*3200:(i+1)*3200].ljust(3200, bytes(1))
            ws.send(json.dumps({"realtimeInput": {"audio": {
                "mimeType": "audio/pcm;rate=16000",
                "data": base64.b64encode(chunk).decode()}}}))
    sender = threading.Thread(target=send_audio, daemon=True)
    sender.start()
    ws.settimeout(0.5)
    with wave.open("reply.wav", "wb") as reply:
        reply.setparams((1, 2, 24000, 0, "NONE", "PCM"))
        result = None
        ending = False
        while True:
            elapsed = time.monotonic() - start
            if elapsed >= 12 and not ending:
                sender.join()
                ws.send(json.dumps({"dodoEnd": True}))
                ending = True
            if elapsed >= 16:
                raise TimeoutError("Live shutdown timed out")
            try:
                message = ws.recv()
                if not message:
                    break
                event = json.loads(message)
            except WebSocketTimeoutException:
                continue
            if "dodoEnded" in event:
                result = event["dodoEnded"]
                continue
            turn = event.get("serverContent", {}).get("modelTurn", {})
            for part in turn.get("parts", []):
                if "inlineData" in part:
                    reply.writeframesraw(base64.b64decode(part["inlineData"]["data"]))
    sender.join()
    print("Full-duplex end status:", result or "unconfirmed or turn-based model")
```

## WebSocket clients

Open `wss://api.dodorouter.com/r/{router_slug}/v1/live`. A server-side client can send its router key in `Authorization: Bearer …` or `x-goog-api-key`. The route also accepts the `key` query parameter. Keep the router key on your server and redact that parameter in reverse-proxy access logs.

Send `setup` as the first JSON message. On native Google steps, DodoRouter selects the model from the routing step and preserves the session options, including voice, transcription and tools. Wait for `setupComplete` before sending `realtimeInput`. Audio chunks travel as base64 inside JSON. Use `serverContent.interrupted` to clear pending playback when the user interrupts. [Gemini Live protocol reference](https://ai.google.dev/api/live).

## Save audio for playback

Audio capture is **off by default**. With participants’ permission, choose what to save when opening the WebSocket. To hear just the model’s replies, send this handshake header.

```http
X-Dodo-Capture-Audio: output
```

| Value | Saved with each turn |
| --- | --- |
| `input` | Microphone audio forwarded to Gemini |
| `output` | Reply audio received from the model |
| `both` | Separate microphone and reply clips |

If your client cannot set headers, add `dodo_capture_audio=output` to the WebSocket query instead. Use exactly one option. Missing, duplicate or unsupported values leave capture off. DodoRouter consumes the option locally. Choose again on each connection, including when resuming a session. Transcription settings are independent.

To hear both speakers in future sessions, use `X-Dodo-Capture-Audio: both` or `dodo_capture_audio=both`. A transcript and a `first_reply_audio` marker cannot restore an unsaved recording. On the conversation timeline, **Read missing replies** can speak the transcript with a local browser voice. This synthetic audio is only a listening aid.

The router owner can listen in the **Conversations** timeline or the individual turn log. WAV clips are stored separately and deleted with the log. To let an agent download saved clips, [grant separate MCP audio access](/docs/agent-access/#give-an-agent-access-to-gemini-live-recordings). Recording alone grants no agent access. Realtime turns are excluded from text evaluations. Save complete microphone audio to [replay a single Gemini Live question on Google or OpenAI](/docs/conversation-replay/#replay-one-gemini-live-turn).

New turns retain selected setup fields for replay alongside system instructions and tools. These include generation and thinking settings, prebuilt voice and language, activity detection, transcription, proactivity and context window compression. The additional settings have a 64 KiB budget. Check for `gemini_settings_truncated` before assuming every option was captured. Earlier recordings can lack these settings.

DodoRouter groups audio by turn. Gemini Duplex and GPT-Live use inferred pauses and socket closure as boundaries. Input includes silence and background sound sent in `realtimeInput.audio` or `mediaChunks`. Output includes audio received even if the client interrupted playback. Clips may not line up exactly with speech. On native turn-based Gemini, disconnecting before completion can discard pending audio. To compare providers, capture timed 16 kHz microphone input throughout the conversation and use [whole-session replay](/docs/conversation-replay/#continuous-replay-with-live-tools).

Capture supports mono 16-bit little-endian PCM with a declared sample rate of 8–48 kHz (for example, `audio/pcm;rate=16000`). Limits are 2 MiB or 4,096 chunks per side per turn and 32 MiB across both sides per connection. If a limit is reached, the rate changes or a chunk cannot be decoded, the stream continues. The dashboard marks affected recordings as partial or unavailable.

## Gemini 4 Live

Choose `gemini-4-live` on a Google step. In the client setup, set `generationConfig.thinkingConfig.thinkingLevel` to `MINIMAL`, `LOW`, `MEDIUM` or `HIGH`. Google can send a short acknowledgement while it continues reasoning. During `IN_PROGRESS`, DodoRouter keeps audio, tool calls and transcripts together until `IDLE`. Clients receive the original events. See [Google’s interaction lifecycle](https://aistudio.google.com/docs/live-api/thinking) and [single-turn replay](/docs/conversation-replay/#replay-one-gemini-live-turn).

## Routing and logs

For a [1011 close](/docs/troubleshooting/#live-voice-closes-with-1011), open the failed request or read MCP `get_log` with `logs:read`. The optional `voice` summary keeps the first failure per attempt, even if the provider later confirms final usage. For example, a model rejection after setup can produce this log metadata.

```json
{
  "voice": {
    "outcome": "error",
    "usage": "final",
    "failures": [
      {
        "attempt": 1,
        "stage": "active_session",
        "reason": "provider_error",
        "provider_code_state": "reported",
        "provider_code": "model_not_found",
        "provider_type": "invalid_request_error",
        "provider_param": "session.model"
      }
    ]
  }
}
```

The optional `provider_param` identifies a recognized protocol field. Dodo never infers it from a message. `provider_status` comes from the error object and `http_status` comes from the WebSocket upgrade. See [agent access](/docs/agent-access/) for the code states.

The WebSocket protocol is unchanged. The summary can be available even when the client never sent `dodoEnd`. A receipt collected during cleanup alone leaves completion unconfirmed.

For native Google sessions, DodoRouter tries Google Live steps in order until Google sends `setupComplete`. That step owns the conversation. To resume after a disconnect, enable Gemini’s `sessionResumption` option, save the latest resumable handle and send it in the next setup on the same router. The original model and provider key must still be configured. Reuse `X-Session-Id` across connections to keep the turns together in Logs.

Open **Conversations → Search requests** to see an in-flight turn. Use **Live flow** to follow activity across routes. Gemini’s `turnComplete` creates a **Realtime** log with the serving model, session ID when supplied, terminal status and reported `usageMetadata`. A disconnect before `turnComplete` can leave that turn without a log. [Audio pricing](/docs/models/#read-token-usage).

Open the turn’s **Conversation** tab to read any speech Gemini transcribed. **You** shows text from `serverContent.inputTranscription` and **Gemini** shows text from `serverContent.outputTranscription`. Either side can appear on its own, including on an interrupted turn. The router collects text already in the stream. Capturing it requires no extra Gemini request or change to the client’s transcription settings. By default, only the transcript and turn metadata are saved from the audio stream.

When the client enables input or output transcription, Google bills the generated transcript tokens at the model’s **text output** rate in addition to audio usage. The Playground requests output transcription when showing a Gemini transcript. The estimate prices the text output Gemini reports once. If Gemini omits transcript tokens from its usage breakdown, their charge can be missing from the estimate. [Google Live API billing](https://ai.google.dev/gemini-api/docs/live-api/best-practices#audio-tokens-and-transcriptions).

In MCP, filter `list_logs` by `provider: "google"` and `session_id`, then call `get_log` with body access. The turn’s text appears in `response_body.transcript.input` and `response_body.transcript.output`. Each speaker’s transcript retains up to the first 64 KiB of UTF-8 text per turn. If text was clipped, the log’s top-level `truncation_flags` includes `input_transcript_truncated` or `output_transcript_truncated` for each affected speaker. A turn without captured text, including a log from before transcript capture, has no `transcript` field. [Agent access](/docs/agent-access/).

### System prompt

Open a turn’s **Conversation** tab and expand **System prompt** to read the instruction text your client sent in the setup Gemini accepted. To inspect the saved JSON, open the turn’s **Trace** tab and expand **Captured fields from Gemini Live setup** under **You sent**. A resumed connection can omit a new instruction even when Gemini retains earlier context.

With `logs:read_bodies`, MCP `get_log` exposes the captured text in `request_body.setup.systemInstruction.parts[].text` on completed and interrupted turns. The router keeps the text parts in order, up to 128 nonempty parts and 64 KiB of UTF-8 text in total. If either limit clips the prompt, `truncation_flags` includes `gemini_system_instruction_truncated`. Logging uses the existing setup frame and requires no additional Gemini call.

An empty `request_body.setup` means the accepted setup supplied no instruction text. A null `request_body` on an older turn means its setup was never captured.

### Tools

Open **Trace → Captured fields from Gemini Live setup** to inspect the tools your client declared. With MCP body access, read `request_body.setup.tools` for definitions and `request_body.setup.toolConfig` for options such as function-calling mode. The router budgets 64 KiB for tool settings separately from the system prompt. Check `truncation_flags` for `gemini_tools_truncated` if a declaration or option is missing. For MCP server tools, the log keeps the server name and transport timing and close options.

### Session timeline

Open **Conversations** and select the conversation to see when events occurred across routes. Select a linked request to inspect its transcript and setup. An agent with `logs:read_bodies` can inspect each turn’s events in `get_log` at `response_body.timeline`. Every event has a `type`, a UTC timestamp (`at`) and elapsed milliseconds from the turn’s first observed event (`offset_ms`).

| Event type | What the router observed |
| --- | --- |
| `text_forwarded` | The router forwarded a `clientContent.turns[].parts[].text` part or a `realtimeInput.text` message. The event carries its `text`, the `source` (`clientContent` or `realtimeInput`) and, for `clientContent`, the boolean `turn_complete` when supplied. |
| `input_transcript`, `output_transcript` | Gemini sent `text` transcribing the user or its reply. Consecutive fragments from the same speaker share an entry timed at the first fragment. |
| `first_reply_audio` | The router detected the first reply audio. Full-duplex timing excludes digital silence and, for Duplex, low-level noise. |
| `tool_call` | Gemini requested a function. Inspect its name, arguments and call ID when supplied. |
| `tool_response` | The client sent a function result. Match it to the call by ID when available. |
| `tool_call_cancellation` | Gemini cancelled the call with this ID. |
| `turn_completed` | Dodo closed a log entry. On native Gemini this follows `turnComplete`. On GPT-Live check `usage.boundary`, and on Duplex check `usageMetadata.boundary`. A pause is inferred. Older billing-only entries can also have this marker. |
| `session_closed` | The session ended without another observed turn event. Include final usage and exclude this marker from reply counts. |

To measure how long before the reply the client sent text, subtract the forwarded event’s `offset_ms` from the first audio event’s `offset_ms` in the same turn. Events observed in the same frame can share a timestamp. The router can measure when it received a reply. Microphone capture, client playback and the model’s decision to answer happen outside its view.

The timeline retains up to 128 text and tool entries sharing a 64 KiB budget per turn, plus the audio and completion markers when observed. Check the log’s top-level `truncation_flags` for `timeline_truncated` before drawing conclusions about missing events. Logs created before timeline capture can still have a transcript and turn completion time. Individual event times are available only on turns recorded with timeline capture.

## Stream timing

On new Gemini Live connections, DodoRouter automatically records timing for provider data frames within each logged turn. No audio opt-in is needed. In MCP, find the turn with `list_logs` filtered by session, then read `get_log` with `logs:read` and `logs:read_bodies`. Extract only `response_body.stream_timing` to share diagnostics. The rest of the log may contain private content.

On bridged calls, rows correspond to emitted Gemini messages. A single OpenAI event can produce multiple messages. For locally generated tool acknowledgements, arrival is the client input callback.

Pair each array in `frames` with `columns` in order. Add microsecond offsets to the connection’s `origin_utc` to compare with synchronized client clocks. Use offset differences within the connection to avoid wall-clock adjustments.

| Field | Meaning |
| --- | --- |
| `seq`, `bytes` | One-based position in this turn and upstream WebSocket message payload size in bytes. |
| `arrival_us` | Dodo starts handling the upstream read that completed the frame. Includes any earlier wait in the socket or mailbox. |
| `dispatch_us` | Dodo hands the batch to the downstream WebSocket server. Frames from one read share arrival and dispatch offsets. |
| `sent_us`, `send` | Local transport write return time and result (`ok`, `error` or `unknown`). Missing observations are null. |
| `queue_in`, `queue_out` | Relay process mailbox length at read entry and write return. Counts all waiting messages, including control and internal messages. |
| `pending_bytes` | Local socket’s `send_pend` after the write, or null when unavailable. A zero can still mean bytes are buffered farther downstream. |
| `audio_us` | Estimated mono PCM16 duration from encoded length and declared rate, zero for non-audio and null for unsupported audio. |
| `output_transcript`, `complete`, `interrupted` | Flags for output transcription, logical turn completion and interruption. One frame can have several flags. |

To investigate starvation, compare cumulative audio duration with elapsed arrival time since first audio, allowing for buffering and interruptions. A deficit at arrival can come from provider pacing, upstream transit or a busy relay. Check mailbox depth and the previous write before blaming the provider. Rising `dispatch_us - arrival_us` points to relay work. Rising `sent_us - dispatch_us` with pending bytes suggests write pressure. For later frames in one batch, subtract the previous write return time instead to isolate each write interval.

A successful write confirms local acceptance only. Compare the last output transcript’s write with the client’s WebSocket receive time, then compare receipt with persistence. The turn completion marker alone cannot separate those delays.

Each turn retains up to 4,096 rows, keeping the first 4,095 and the last on overflow. Check `dropped` for omitted rows before calculating gaps. Older logs have no frame timing.
