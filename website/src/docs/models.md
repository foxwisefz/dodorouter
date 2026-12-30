---
title: Models & Pricing
description: How DodoRouter syncs model capabilities and pricing, and how subscription keys are costed.
section: Providers & Models
order: 10
---

# Models & pricing

Use [Live voice](/docs/api/gemini-live/) for Google `gemini-live-1` and `gemini-live-duplex-1`. Duplex is duration billed, including silence. A missing estimate means unknown cost.

Choose `gpt-live-1.2` for [GPT-Live audio over the Gemini protocol](/docs/api/gemini-live/#switch-to-gpt-live-1-2). Audio uses duration pricing. The timeline adds reported Responses token charges to connected time and shows each component separately.

## Choose a model

When you add a routing step, choose a provider and then a model. DodoRouter syncs model IDs, context limits, capabilities and list prices from the models.dev v2 catalog. Realtime entries include Google’s Gemini 3.8 Live and Gemini 4 Live. Each request uses the serving provider’s price at the time of the request. [models.dev v2 catalog](https://models.dev/experimental/v2.0/api.json) · [Google model entries](https://models.dev/experimental/v2.0/providers/google.json).

**Custom…** lets you enter a provider-supported ID missing from the catalog. Cost estimates require a matching price.

Check that the model and the routing step support the input your client sends. For example, a Codex session with native tool-history items may need a Responses-format step. A step set to provider-default reasoning lets the client supply its own reasoning settings. [Responses input compatibility](/docs/api/responses/#typed-input-items).

## Compare actual spend and list price

| Figure | What it measures | When to use it |
| --- | --- | --- |
| **Actual** | Estimated metered spend for the token usage and provider key. A subscription key can show zero marginal spend. | Track spending on the keys you use today. |
| **List price** | The value of the same usage at pay-as-you-go API prices, when pricing is available. | Compare models across a mixture of subscription and metered keys. |

The dashboard offers a cost-basis switch when list pricing is recorded. A missing usage or price can make an estimate unavailable. Treat an unknown cost as missing data. [Dashboard spending](/docs/dashboard/#dashboard) · [Compare candidate models](/docs/evaluations/#read-the-results).

## xAI search usage

[Native xAI Responses](/docs/api/responses/#native-xai-search) report input, output and cached tokens alongside separate search counters. The dashboard token estimate excludes standalone search charges. Inspect **Reported usage** for the provider’s full usage object, including `cost_in_usd_ticks` when present.

## Speech pricing

[ElevenLabs synthesis](/docs/api/speech/) uses a separate character-based list estimate on completed calls. The [ElevenLabs API rates](https://elevenlabs.io/pricing/api) used here are $0.04 per 1,000 input characters for Flash and Turbo v2 and v2.5, and $0.08 for Multilingual v2, Eleven v3 and Eleven v4. Other model IDs have no estimate. See [synthesis usage](/docs/api/speech/#inspect-a-synthesis) for provider-reported character costs, including interrupted calls. DodoRouter counts input graphemes, so provider normalization, account credits and negotiated rates may change the amount billed.

## Read token usage

For streamed Gemini text generation, DodoRouter combines visible text parts in order and excludes parts marked as thoughts from the answer. [Pipeline experiments](/docs/pipeline-experiments/) use this visible text for narration.

Catalog pricing can distinguish input, output, cache-read and cache-write tokens. DodoRouter uses the usage the provider reported, including nested cache-write counts on compatible endpoints. Responses clients can also receive cached-input and reasoning-token details. If a detail is absent, consult the recorded provider usage before concluding its value was zero.

Audio-capable models have separate input and output capability flags. When the catalog supplies audio rates and the provider reports the required token breakdown, DodoRouter prices audio and text separately. Missing rates or an ambiguous split between cached audio and text leave the estimate unavailable. Realtime logs retain the original usage breakdown for each turn.

OpenAI Realtime calls on Codex OAuth connections record zero marginal plan cost. Compare the estimated list cost at OpenAI API rates when the model is priced.

[Gemini clients routed to OpenAI](/docs/api/gemini-live/#switch-to-openai-realtime) use OpenAI Realtime pricing, including response usage across function calls. Separate input transcription charges are outside this estimate.

For Gemini Live, `promptTokenCount` includes the context Google processed for this turn. `responseTokenCount` counts the generated response. The modality details identify text and audio tokens. For Gemini 3.8 Live and Gemini 4 Live, the estimate uses the reported text and audio input counts. These can add up to less than the aggregate prompt count. DodoRouter leaves the difference unpriced. Separately reported thinking tokens are priced once at the text output rate, whether or not they appear in the aggregate total. DodoRouter preserves Google's `totalTokenCount` and leaves cost blank if the reported counts cannot be priced. [Gemini Live logs](/docs/api/gemini-live/#routing-and-logs) · [Google usage fields](https://ai.google.dev/api/live#UsageMetadata) · [Google’s billing explanation](https://discuss.ai.google.dev/t/gemini-3-8-live-missing-billable-token-details-and-pre-generation-spending-bounds/188765/2).
