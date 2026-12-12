---
title: Streaming speech synthesis
navTitle: Speech synthesis
description: Stream ElevenLabs speech with per-request voice settings, interrupt synthesis and measure character usage.
order: 8.5
---

# Streaming speech synthesis

Use `POST /r/:router_slug/v1/audio/speech` to stream narration from [ElevenLabs](https://elevenlabs.io/docs/api-reference/text-to-speech/stream). The app chooses the voice and model on each call. The router owner chooses the upstream credential.

## Enable a router

1. Add an ElevenLabs API key in **Provider connections**.
2. Open **Edit Router**, choose the connection under **Speech synthesis** and save. This works with an empty routing chain. Every active router key for that router can now request synthesis.
3. Use your router key on your server. Set **Speech synthesis** back to **Off** to disable the endpoint.

## Synthesize a sentence

Set the [router URL and key](/docs/api/#base-url-authentication), then replace the example voice ID with one available on your ElevenLabs account.

```bash
curl --fail-with-body "$DODO_ROUTER_URL/v1/audio/speech" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -H "X-Dodo-Cancel-Id: 5fb04b54-ea7d-44a5-8396-f0d3c56bd141" \
  -H "X-Session-Id: bedtime-042" \
  -H "X-Dodo-Span-Id: narration-1" \
  -H "X-Dodo-Parent-Span-Id: writer-1" \
  -d '{
    "input": "Once upon a time, the moon lost its shoes.",
    "voice": "JBFqnCBsd6RMkjVDRZzb",
    "model": "eleven_flash_v2_5",
    "output_format": "pcm_24000",
    "voice_settings": {
      "stability": 0.47,
      "similarity_boost": 0.76,
      "speed": 0.95
    }
  }' --output sentence.pcm
```

This example streams mono signed 16-bit little-endian PCM at 24 kHz. It has no WAV header. For example, listen locally with `ffplay -f s16le -ar 24000 -ac 1 sentence.pcm`. Read the response's `x-request-id` to link [application playback events](/docs/api/events/#distinguish-playback-from-generation).

## Choose a voice per character

Send one request per passage. Change the voice ID and `voice_settings` for each speaker. Keep the same session ID across Gemini Live, writing and narration. Give each synthesis a separate span and cancellation ID.

| Field | Accepted values |
| --- | --- |
| `input` or `text` | Nonempty text, at most 160,000 UTF-8 bytes. Model-specific limits also apply. |
| `voice` or `voice_id` | Required ElevenLabs voice ID. |
| `model` or `model_id` | Required with `input`. With native `text`, defaults to `eleven_multilingual_v2`. |
| `voice_settings` | An object passed through as supplied, including nested settings, zeroes and false values. |
| `output_format` | Defaults to `pcm_24000`. Accepts the [ElevenLabs streaming formats](https://elevenlabs.io/docs/api-reference/text-to-speech/stream) for PCM, MP3, Opus, μ-law and A-law. The legacy `response_format: "pcm"` selects 24 kHz PCM only. |

Use one name per field. Voice and model IDs accept 1–128 letters, digits, underscores or hyphens. DodoRouter also forwards the following JSON fields to the streaming endpoint.

- **Continuity** — `previous_text`, `next_text`, `previous_request_ids`, `next_request_ids`. Use ElevenLabs request IDs for stitching. Each list accepts up to three IDs.
- **Pronunciation** — `language_code`, `pronunciation_dictionary_locators` (up to three), `apply_text_normalization`, `apply_language_text_normalization`.
- **Generation** — `seed`, `use_pvc_as_ivc`, `audio_effects`.

Set `output_format`, `enable_logging` and the deprecated `optimize_streaming_latency` (0–4) in the URL query or as typed JSON fields. Specify each option once. `enable_logging` affects ElevenLabs only. DodoRouter still records the request, including continuity text and settings. Provider plan, model and format restrictions still apply. Unknown top-level fields are rejected. DodoRouter makes one upstream attempt.

## Interrupt a live request

Generate a fresh UUID for each call and send it in `X-Dodo-Cancel-Id`. When a listener interrupts, stop local playback, discard buffered audio and send this request concurrently using the same router and key. In Elixir, use `Ecto.UUID.generate()` and keep the UUID with the active narration task.

```bash
curl "$DODO_ROUTER_URL/v1/audio/speech/cancel" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"cancel_id":"5fb04b54-ea7d-44a5-8396-f0d3c56bd141"}'
```

A `202` acknowledges the signal. It applies only to matching active streams, including those waiting for provider headers. Signals are not queued for future calls. Reusing an ID can stop multiple streams. A cancellation can race with completion, and ElevenLabs may still charge for work already started.

The original call returns `499` if cancelled before audio starts. After streaming begins the HTTP status stays `200` and audio ends early. Inspect the final log for `cancelled`, `failed` or `completed`. Closing the client stream also stops synthesis on the first failed write, which can take until the next audio chunk.

## Inspect a synthesis

| Response header | Log field | Meaning |
| --- | --- | --- |
| `x-request-id` | `request_id` | DodoRouter ID for linking playback evidence |
| `request-id` | `provider_request_id` | ElevenLabs ID when available |
| `x-dodo-input-characters` | `characters` | Input graphemes before normalization |
| `character-cost` | `character_cost` | Numeric provider usage when reported. Missing usage stays unknown. |

Usage headers arrive with the first audio. A cancelled request can have a nonzero provider cost. The [API list estimate](/docs/models/#speech-pricing) is separate. The response summary also records format, time to first audio, bytes received and chunks. Duration is derived from PCM or telephony bytes and is unknown for MP3 and Opus.

To measure wasted synthesis, correlate the synthesis span with [playback events](/docs/api/events/#distinguish-playback-from-generation) from the device. Record actual playback and discarded buffers separately. Generated bytes alone cannot establish what someone heard.

Audio storage is off by default. For `pcm_24000`, send `X-Dodo-Capture-Audio: output` to keep a WAV preview of up to 2 MiB of PCM. Interrupted or truncated previews are marked partial. Other formats stream without a saved clip. The log owner and authorized [MCP clients](/docs/agent-access/#give-an-agent-access-to-gemini-live-recordings) can access previews. Chat replay and evaluations exclude synthesis logs.
