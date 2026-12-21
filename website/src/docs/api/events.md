---
title: Application events and OpenTelemetry
navTitle: Application events
description: Join application events, playback acknowledgments and OpenTelemetry spans to the same conversation as model requests.
order: 8.4
---

# Application events

Use the same session ID across the voice, writing and synthesis routers for one conversation. Send application events through any of those routers with its own [router key](/docs/api/#base-url-authentication). Keep that key on your backend. A device can report playback to your backend for forwarding.

For voice reconnects, see the [context continuity contract and Elixir example](/docs/api/context-continuity/).

## Link model requests

Use the same `X-Session-Id` on the chat, voice and speech requests. These optional headers describe the call in the timeline. DodoRouter consumes them locally.

| Header | Meaning |
| --- | --- |
| `X-Dodo-Span-Id` | Unique ID for this call. Defaults to its request ID. |
| `X-Dodo-Parent-Span-Id` | Parent span, such as the Gemini function call ID that started a writer. |
| `X-Dodo-Cause-Id` | The specific event ID or request ID that triggered the call. |
| `X-Dodo-Track` | Optional track override. Choose `model`, `writing`, `tools`, `synthesis`, `application`, `microphone` or `playback`. |

On a live WebSocket, use a parent ID to group all turns. A span ID on the handshake is shared by every turn. Keep event and span IDs unique across the conversation so links resolve unambiguously. Send the request's returned `x-request-id` as `request_id` on linked application events. Request starts are estimated from the completion timestamp and latency. Use explicit causal links to distinguish concurrent work. Keep clocks synchronized and send the actual occurrence time for buffered events.

Use the [Elixir event helper](/docs/elixir-replay/) to batch observations from Phoenix.

## Record a cancellation

`POST /r/:router_slug/v1/events` accepts JSON. It records what happened in your application without invoking a model. In the example, the writer generated 183 words before a new speech signal cancelled the request.

```bash
curl "https://api.dodorouter.com/r/$ROUTER_SLUG/v1/events" \
  -H "Authorization: Bearer $DODO_ROUTER_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "session_id": "bedtime-042",
    "events": [
      {
        "event_id": "speech-2",
        "name": "speech.detected",
        "occurred_at": "2026-12-12T19:31:03.010Z",
        "span_id": "conversation"
      },
      {
        "event_id": "cancel-1",
        "name": "story.generation.cancelled",
        "occurred_at": "2026-12-12T19:31:03.028Z",
        "span_id": "writer-1",
        "parent_span_id": "conversation",
        "cause_id": "speech-2",
        "attributes": {
          "reason": "speech_detected",
          "generated_words": 183,
          "delivered_words": 0
        }
      }
    ]
  }'
```

For a single event, post the event object directly. In a server-side JavaScript application, the [standalone SDK](/sdk/dodo.mjs) places custom fields into `attributes` for you.

```js
import {createClient} from "./sdk/dodo.mjs"

const dodo = createClient({
  router: process.env.ROUTER_SLUG,
  apiKey: process.env.DODO_ROUTER_KEY,
  session_id: "bedtime-042"
})

await dodo.event("story.generation.cancelled", {
  event_id: "cancel-1",
  cause_id: "speech-2",
  generated_words: 183,
  delivered_words: 0
})
```

## Event fields

| Field | Meaning |
| --- | --- |
| `name` | Required. Choose a descriptive name for the observation. |
| `session_id` | Required on the event, batch, or router session header (default `X-Session-Id`), in that order of precedence. Use a new ID for each conversation. |
| `event_id` | Stable ID for retries and causal links. Defaults to a new UUID. |
| `occurred_at` | ISO 8601 timestamp with an offset or `Z`. Defaults to server receipt time. Send actual event times when buffering. Keep device and server clocks synchronized. |
| `span_id` and `parent_span_id` | Identify an operation and its parent, for example a writing job under a live conversation. |
| `cause_id` | ID of the event that caused this event. Events can arrive out of order. |
| `request_id` | DodoRouter request ID to correlate with a model call. |
| `attributes` | JSON object of application data. Omit secrets and audio bytes. |

Names and IDs accept up to 255 bytes without control characters. A batch accepts 1–100 events and up to 1 MiB of compact JSON. Attributes are limited to 16 KiB and 16 levels of nesting. NUL characters are invalid.

A successful response uses HTTP 200. The server returns IDs in submission order. Resending the same event ID in the same session on the same router keeps the original event and counts a duplicate. Reuse the original ID if a response is lost.

```json
{"accepted":2,"duplicates":0,"event_ids":["speech-2","cancel-1"]}
```

Validation errors reject the entire batch with HTTP 400 and a zero-based event index where applicable. Check the key and router slug on 401, the subscription on 402, the batch size on 413 and the JSON content type on 415.

## Distinguish playback from generation

Give each audio segment an `attributes.audio_id` shared across its lifecycle. Report events only when the corresponding component observes them.

| Event | Evidence |
| --- | --- |
| `audio.synthesized` | Speech provider produced audio. Include `duration_ms` when known. |
| `audio.delivered` | The device acknowledged delivery. |
| `playback.started` | The player began rendering the segment. |
| `playback.progress` | The player reached `position_ms` in the segment. |
| `playback.completed` | The player reached the end. |
| `playback.interrupted` | Playback stopped early. Include `position_ms`, `reason` and a `cause_id` linking to the interrupting event. |
| `playback.discarded` | The player discarded queued content. Include the discarded length or word count when known. |

A device acknowledgment describes player behavior. It cannot prove the listener heard the sound. Missing acknowledgments leave playback unknown.

### Listen to a device reconstruction

By default, **Play** mixes saved source clips, including microphone input and generated audio the application may have discarded. Switch on **Device reconstruction** in the conversation timeline to hear an approximation of acknowledged output only. Switch it off to return to the source mix.

Give each uninterrupted playback segment a unique string `audio_id` within the conversation. Link `playback.started` to the DodoRouter `request_id` for exactly one saved output clip. Send positions as whole milliseconds from the beginning of that clip. The starting position defaults to zero. The following example plays 1.5 seconds beginning one second into the clip.

```json
{
  "session_id": "bedtime-042",
  "events": [
    {
      "name": "playback.started",
      "occurred_at": "2026-12-12T19:31:07.000Z",
      "request_id": "b3c5db59-6381-41ad-b9c2-138a7860bf66",
      "attributes": {"audio_id": "chapter-1-a", "position_ms": 1000}
    },
    {
      "name": "playback.interrupted",
      "occurred_at": "2026-12-12T19:31:08.500Z",
      "request_id": "b3c5db59-6381-41ad-b9c2-138a7860bf66",
      "attributes": {"audio_id": "chapter-1-a", "position_ms": 2500, "reason": "speech_detected"}
    }
  ]
}
```

The monitor starts at the reported start time and plays at 1× up to the last position reported by `playback.progress`, `playback.completed` or `playback.interrupted`, limited by the saved clip. A completion without a position cannot extend playback beyond the last known position. It assumes uninterrupted playback within each segment and cannot reproduce device effects or buffering. Split pauses, seeks and resumes into separate IDs with explicit starting positions.

Discarded IDs, duplicate starts, conflicting request IDs, backward positions and segments without a confirmed range stay silent. The monitor also stays silent on a truncated timeline. Use a separate ID for any discarded queue tail so it does not invalidate the played segment.

## OpenTelemetry JSON spans

Send uncompressed [OTLP/HTTP JSON trace exports](https://opentelemetry.io/docs/specs/otlp/#otlphttp) to `POST /r/:router_slug/v1/traces` with the same authorization and JSON content type. This endpoint projects spans onto the conversation timeline. It supports a subset of the export format.

- Each span under `resourceSpans[].scopeSpans[].spans[]` becomes a timed event with the span name, start time, duration in milliseconds, trace ID, span ID and parent span ID. Each nested span event becomes another observation. Split batches so these total at most 100 observations.
- Use the `session.id` span attribute to join model requests. Otherwise the resource's `session.id`, router session header, then trace ID supply the session. Set the `dodo.request_id` span attribute to correlate a request.
- Include hexadecimal trace and span IDs, `startTimeUnixNano` and `endTimeUnixNano`. Nested events use `timeUnixNano`. Timestamps are stored to microsecond precision. Stable span IDs and nested event order make retries idempotent.
- Supported attribute values include strings, booleans, integers, doubles, arrays and key-value lists. The projection retains the resource's `service.name` and the span and event attributes. It omits other resource metadata, status, links and instrumentation scope data.
- A successful export returns HTTP 200 with `{}`. Binary Protobuf, gRPC, logs and metrics are outside this endpoint.
