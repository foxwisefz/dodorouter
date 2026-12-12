---
title: Application events and OpenTelemetry
navTitle: Application events
description: Join application events, playback acknowledgments and OpenTelemetry spans to the same conversation as model requests.
order: 8.4
---

# Application events

Use the same session ID across the voice, writing and synthesis routers for one conversation. Send application events through any of those routers with its own [router key](/docs/api/#base-url-authentication). Keep that key on your backend. A device can report playback to your backend for forwarding.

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

For a single event, post the event object directly. In a server-side JavaScript application, the repository's `sdk/dodo.mjs` helper places custom fields into `attributes` for you.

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

## OpenTelemetry JSON spans

Send uncompressed [OTLP/HTTP JSON trace exports](https://opentelemetry.io/docs/specs/otlp/#otlphttp) to `POST /r/:router_slug/v1/traces` with the same authorization and JSON content type. This endpoint projects spans onto the conversation timeline. It supports a subset of the export format.

- Each span under `resourceSpans[].scopeSpans[].spans[]` becomes a timed event with the span name, start time, duration in milliseconds, trace ID, span ID and parent span ID. Each nested span event becomes another observation. Split batches so these total at most 100 observations.
- Use the `session.id` span attribute to join model requests. Otherwise the resource's `session.id`, router session header, then trace ID supply the session. Set the `dodo.request_id` span attribute to correlate a request.
- Include hexadecimal trace and span IDs, `startTimeUnixNano` and `endTimeUnixNano`. Nested events use `timeUnixNano`. Timestamps are stored to microsecond precision. Stable span IDs and nested event order make retries idempotent.
- Supported attribute values include strings, booleans, integers, doubles, arrays and key-value lists. The projection retains the resource's `service.name` and the span and event attributes. It omits other resource metadata, status, links and instrumentation scope data.
- A successful export returns HTTP 200 with `{}`. Binary Protobuf, gRPC, logs and metrics are outside this endpoint.
