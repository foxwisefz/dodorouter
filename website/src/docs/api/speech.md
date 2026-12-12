---
title: Streaming speech synthesis
navTitle: Speech synthesis
description: Stream ElevenLabs speech as 24 kHz PCM, inspect synthesis timing and correlate playback with a conversation.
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
  -H "X-Session-Id: bedtime-042" \
  -H "X-Dodo-Span-Id: narration-1" \
  -H "X-Dodo-Parent-Span-Id: writer-1" \
  -d '{
    "input": "Once upon a time, the moon lost its shoes.",
    "voice": "JBFqnCBsd6RMkjVDRZzb",
    "model": "eleven_flash_v2_5",
    "response_format": "pcm"
  }' --output sentence.pcm
```

The response is streamed mono signed 16-bit little-endian PCM at 24 kHz. It has no WAV header. For example, listen locally with `ffplay -f s16le -ar 24000 -ac 1 sentence.pcm`. Read the response's `x-request-id` to link [application playback events](/docs/api/events/#distinguish-playback-from-generation).

| Field | Accepted values |
| --- | --- |
| `input` | Required nonempty text, at most 160,000 UTF-8 bytes. Model-specific character limits also apply. |
| `voice` | Required ElevenLabs voice ID. |
| `model` | Required ElevenLabs model ID, for example `eleven_flash_v2_5`. |
| `response_format` | Optional. Only `pcm` is supported. |

IDs accept 1–128 letters, digits, underscores or hyphens. Other request fields are rejected. DodoRouter makes one upstream attempt. If a stream breaks after audio starts, the HTTP status has already been sent. Inspect the log for its final outcome before retrying.

## Inspect a synthesis

Use a shared session ID across orchestration, writing and narration. Each speech log records the input, voice and model. The response summary includes the time to first audio, total bytes, chunk count, generated audio duration and character count. Look for `completed`, `failed` or `cancelled`. A failed write to the requesting client cancels the provider stream and records status 499 in the log. A disconnect may only become visible on the next write.

Audio storage is off by default. Send `X-Dodo-Capture-Audio: output` to keep a WAV preview of the first 2 MiB of PCM with the log. The preview is marked partial if interrupted or truncated. The log owner and authorized [MCP clients](/docs/agent-access/#give-an-agent-access-to-gemini-live-recordings) can access it. Synthesized audio alone cannot establish device playback.

The log preserves a numeric `character-cost` header as `character_cost` when supplied. This is separate from the estimated [API list price](/docs/models/#speech-pricing). Actual dollar spend remains unknown. To compare another voice, make a new speech request. Chat replay and evaluations exclude synthesis logs.
