---
title: Troubleshooting & FAQ
navTitle: Troubleshooting & FAQ
description: Common errors and questions, and what actually causes each one.
section: Operations
order: 19
---

# Troubleshooting & FAQ

Start with the HTTP status and the endpoint your client called. If the request reached a provider, open its Trace to find the first failing attempt. The same status can have different causes on the proxy and on the MCP endpoint.

## Connection and authentication

### Voice stopped connecting after choosing GPT-Live

Use the [Gemini Live bridge](/docs/api/gemini-live/#switch-to-gpt-live-1-2) for `gpt-live-1.2`. A native Realtime client needs a Realtime step such as `gpt-realtime-2.1`. For Gemini clients, a close code of 1008 mentioning the backend means the setup declared functions without an explicit backend. Choose **Edit → GPT-Live tool backend** or omit tools. Check Live access with an OpenAI project key if setup fails on Codex.

### MCP refresh returns `invalid_grant`

[Reconnect the MCP client](/docs/agent-access/#reconnecting-after-the-oauth-upgrade)
if its refresh token predates the OAuth upgrade. If a confidential client gets
`invalid_client`, verify its registered authentication method. A client with
no recorded method needs a new registration. Changing a router API key will
not refresh an OAuth connection.

### 401 Invalid API key

For [application routes](/docs/api/application-routes/), check that the router still belongs to the application in the URL. Send exactly one `X-Dodo-Route` header with its slug and the matching router API key.

Open **Connect your app → Check your URL and key** and run the command in the same environment as your app. A `200` confirms that the router slug and key work together. If you get `401`, set `DODO_ROUTER_API_KEY` to an active key for the router in the URL. Create a key under **Settings → Legacy route keys** if you no longer have the secret. The key entered on **Provider connections** is for the upstream service. [Provider keys and router keys](/docs/concepts/#provider-keys-vs-router-api-keys).

### 404 at `/v1/v1/messages`

Set the Anthropic SDK base URL to the router root, for example `https://api.dodorouter.com/r/my-agent`. The SDK adds `/v1/messages` when you call `messages.create`. For a cURL request, use the complete path. [SDK base URLs](/docs/api/#base-url-authentication).

### 402 Payment Required

Hosted service only: the account owning this router doesn't have an active subscription. Visit Billing to subscribe. Doesn't apply to self-hosted instances unless you've configured Stripe billing yourself.

### "No routing configured for router '…'"

The router has zero routing steps. Add at least one on the router's page under Primary model and fallbacks.

### "Choose a key for this provider and plan"

Open the step under **Primary model and fallbacks**. The key picker lists credentials for that provider and plan. For a z.ai or Moonshot coding step, add a coding subscription key on **Provider connections**, or edit the step to use the standard API with a standard key. If an older step already has a mismatched key, **Router setup** points to the assignment that needs attention.

### ChatGPT authorized but the connection was not saved

If the storage token expired, the server administrator needs to renew the Infisical machine identity token, update `INFISICAL_TOKEN` and restart DodoRouter with the updated environment. For denied access, check `INFISICAL_PROJECT_ID`, the environment and folder write permissions. See [Self-hosting](/docs/self-hosting/). Retry the connection once storage works. An existing label conflict can be resolved by renaming the conflicting connection.

Server logs identify the save stage, HTTP status when available and failure category. Never include credentials in support messages.

## Request and provider errors

### Audio requests fail during setup

Getting 404 with Gemini Live? Replace the Google service path with `/v1/live` and use a direct WebSocket client. Copy the full URL from **Connect your app → Live voice**. For Duplex, keep sending 16 kHz PCM during pauses or the conversation can stall.

For `gpt-realtime-2.1`, use the router’s `/v1/realtime` WebSocket URL. HTTP `426` means the server needs a WebSocket upgrade. HTTP `400` can mean the chain lacks an eligible OpenAI Realtime step, or that the request supplied an unsupported option such as an idempotency key. If the socket opens and reports `upstream_unavailable`, check the provider key and the model access on each eligible step. [Realtime setup](/docs/api/realtime/).

For a WAV or MP3 sent to `/v1/chat/completions`, choose a Chat Completions audio model such as `gpt-audio-1.5`. An `unsupported_chat_audio` error means the routing chain has no step that can carry this request in Chat Completions format. [Audio request example](/docs/api/chat-completions/#audio-input-and-output).

### How do I find the request behind a failure on the dashboard?

In **Costs → Route performance**, choose the router and time window, then select **Failed** under **Request outcomes**. Open a request to see its **Trace** and inspect the response from each attempted provider. Choose **Recovered by fallback** to investigate requests that reached the client after an earlier attempt failed. **Back** restores the filtered list. [Dashboard guide](/docs/dashboard/#dashboard).

### 502 "All providers failed"

The router could not return a successful response. Open the request's **Trace** in **Conversations → Search requests** and read the error on each attempted step. A provider authentication error points to the key on that step. A rate limit points to that provider's quota. If streaming has already begun, the client may receive an error event inside an HTTP 200 response. [API errors](/docs/api/#error-responses).

### 400 "Input exceeds context window of this model"

A provider reported that the request exceeded its model's context window. Open the request's **Trace** to see which steps ran. Shorten the input or choose a model with a larger window. To let a larger model handle an overflow automatically, add it as a fallback and turn off **Skip fallback on context overflow**. [Routing and fallback](/docs/concepts/#routing-steps-fallback).

### 400 when tagging an application user

Send a single `X-Dodo-User-Id` header containing a nonblank UTF-8 ID of at most 255 bytes without control characters. [End-user attribution](/docs/api/#track-usage-by-application-user).

### A routing step shows "invalid" or "out of credits" next to its assigned key

DodoRouter tracks key health from real dispatch outcomes. Fix or replace the key on the Providers page; the warning links straight there.

### Internal proxy exception in a fallback step

An **Internal proxy exception** means DodoRouter crashed while executing that
step; it is not an error response from the provider. The Trace keeps earlier
attempts and their errors, then identifies the provider and model of the step
that crashed. For example, an OpenAI authentication failure followed by an
Anthropic conversion exception appears as two separate attempts.

If no outbound body was recorded, the log cannot establish whether that step
sent a request. It does not claim the request passed through unchanged.

Older crash logs may show only one attempt labeled with the first provider,
even when a later step crashed. Those records lost the earlier attempt history;
the fix cannot reconstruct it. Use server logs and the request ID to recover
the original sequence when available.

### Do I need to send a real model name?

No — see [The model field is ignored](/docs/api/#the-model-field-is-ignored). DodoRouter always uses the model configured on the routing step it's attempting.

## Production deployments

### A blank-version deploy fails while waiting for Build & Release

Open the **Build & Release** run for the commit you selected on `main`. If it
failed, fix the build before deploying that commit. If the deploy timed out
and the build is still running, let it publish, then run **Deploy to Production**
again with the version blank. You can also enter a specific published version.

Older deploy workflows could report “Target version … is not newer than current”
with the same version on both sides when a merge was still building. Once the
new release appears on GitHub, rerun the deploy with **Force full install** off.

## Agent access and OAuth

### 401 on `/mcp`, even with a valid router key

The MCP endpoint doesn't take a router API key at all — that key sends traffic, and reading traffic back is a separate grant. Connect the agent over OAuth instead: `claude mcp add --transport http dodorouter {base_url}/mcp`, then approve it in the browser. See [Agent access](/docs/agent-access/).

### Claude cannot register with DodoRouter's sign-in service

For a Claude custom connector, use `https://api.dodorouter.com/mcp`, **Sign in
now**, and **Register automatically**, with no request headers.

Earlier server releases advertised the OAuth client authentication method
`client_secret_post` but returned `400 invalid_client_metadata` when Claude
registered with it. They also stored issued client-secret hashes outside the
field used by token authentication, so a registered confidential client could
receive `invalid_client` during token exchange.

Update DodoRouter, then remove and re-add the connector to get a fresh client
registration. Changing the sign-in timing alone does not resolve this server
bug. A router's proxy API key is not an OAuth client ID or secret.
See [the connection settings](/docs/agent-access/#claude-web-and-desktop).

## Cache usage

### Why did my prompt cache stop hitting?

Open the diverging request's **Cache evidence** or read `get_log.cache_diagnosis` through MCP. `prefix_changed` names the first changed component and one-based item index (tools, system prompt, or conversation message); breakpoint changes are reported separately. The signatures contain no prompt text or tool names and survive body truncation/removal. They identify a structural change, not a proven provider cache invalidation.

With an unchanged shared prefix, `cache_expired` means the gap exceeded a uniform, explicitly requested TTL (likely); `parallel_race` means the compared request overlapped this one (possible). `provider_no_hit` means zero reported cache-read tokens with no structural difference found, not a confirmed provider defect. `unknown` covers missing baselines, routing changes, and parameter changes whose cache effects are unknown. Missing cache usage is `unreported`, never an assumed zero.

The comparison sees only completed logs available when this row was written. It cannot see provider shards, exact expiry, all concurrent requests, or external traffic; it does not invent a `different_shard` diagnosis. Mixed or omitted TTLs do not establish an expiry. Concurrent or forked traffic sharing a session may compare unrelated turns; diagnostics use only the session ID the client already supplies. Sessionless global prefix lookup and exact token-offset localization are not included.

### Codex shows zero cache reads while Dodo's logs show hits

Earlier Responses egress returned only input/output/total tokens, dropping
`input_tokens_details.cached_tokens`. It also omitted output reasoning details.
The formatter now restores both detail objects. Update DodoRouter if the final
`response.completed` usage omits details present in the provider's usage.

## Coding client and tool history errors

### OpenClaw reports an incomplete or malformed tool call through Codex

Earlier DodoRouter versions could return parallel tool calls with empty
arguments even when Codex supplied valid JSON. The Codex backend sometimes
sends the entire argument string in `response.function_call_arguments.done`
without any argument deltas; the old converter ignored that event.

Update DodoRouter. The Responses adapter now recovers arguments from completion
events and item snapshots, sending only bytes that have not already reached
the client. A request marked successful or fallback in an older log can still
contain empty tool arguments: the stored response is already converted, not
the provider's raw stream. Upgrading the client alone does not fix this
conversion bug.

### Tool continuation fails with `messages[3].role is required`

Earlier DodoRouter versions passed Responses `function_call` and
`function_call_output` items into Chat Completions message sanitization, which
erased the call arguments and result instead of translating them. A first
turn could succeed while returning a tool error for repair failed immediately.
Update DodoRouter: function calls, text tool results, function definitions and
named tool choices are now translated per routing attempt.

An attempt reporting `unsupported_responses_item` contains a native item that
cannot be translated for that route. Its error names the item type and field;
no provider request is sent for that attempt. Configure a Responses-format
provider for reasoning items, built-in tools, `additional_tools` or non-text
tool outputs. Do not remove required history to suppress the error.

### Codex resume: `content[0].text` received an array

Earlier Responses conversion wrapped structured assistant output blocks inside
`output_text.text`, which must be a string. Assistant content arrays now remain
arrays of blocks. This fixes a case where a single-turn smoke test passed but
the next turn of the same session failed.

### Codex Responses-Lite requires `reasoning.context` to be `all_turns`

Earlier Responses ingress kept only the client's reasoning effort, losing
`context` while forwarding the Responses-Lite header. The full client reasoning
object now survives conversion. Update DodoRouter if this field disappears
between the incoming and outbound requests; do not strip the header or hardcode
context as a workaround. Provider-default routing does not erase client settings.

### Codex: `input[0].content` is null

Earlier DodoRouter versions treated Codex's `additional_tools` input item as a
normal developer message, replacing its type and tools with `content: null`.
The Responses conversion now preserves non-message typed input items. If the
outbound request shows this corruption, update DodoRouter; do not work around it
by deleting the client's tools or inserting empty text.

Inspect each attempt in the request's Trace: the last fallback's error can be
different from the initial provider's rejection. A final `developer`-role error
does not explain an earlier Responses `invalid_type` error. A fallback to a
different API format may still be incompatible with native Responses items.

## Live voice closes with 1011

Open **Conversations → Search requests** and select the failed request. The voice panel separates the upstream failure from the client close code. In MCP, use `get_log` with `logs:read` and inspect `voice.failures` in order.

| Stage | What to check |
| --- | --- |
| `connect` | Check the configured connection for `missing_key`. For `connection_failed`, check reachability from the router. |
| `upgrade` | Check the upstream HTTP status when present. A 429 indicates a provider limit. |
| `setup_write` | Dodo could not send the setup or restored context. Check the upstream connection. |
| `provider_ack` | The provider did not confirm setup. Compare `read_failed`, `timeout`, `provider_closed` and `provider_error` before changing configuration. |
| `active_session` | The provider accepted setup. Check the provider code, or the delegated backend for `delegation_failed`. |
| `shutdown` | Check partial audio and final usage before retrying. |

**OpenAI credit balance exhausted** means OpenAI returned `credit_balance_exhausted`. Check which connection handled the failed attempt. Ask its billing owner to [restore the API organization’s prepaid balance](https://help.openai.com/en/articles/8264644-setting-up-and-managing-prepaid-api-billing) and wait for the balance to update before retrying. Older logs that show **Withheld** cannot establish this diagnosis.

For a setup rejection, check **Parameter** (`provider_param`) before changing the client or route. `invalid_request_error` can describe many different fields. If the provider omits the path or sends one outside the allowlist, the field remains unknown. Logs from v0.1.194 combined code, type and status and discarded the path.

A failed call can still incur charges. A generic 1011 from an older release cannot identify the original cause.

## Full-duplex audio ends early

For a permanent end, send [`dodoEnd` and keep reading](/docs/api/gemini-live/#finish-a-full-duplex-call). Inspect `dodoEnded.outcome` before declaring success. Gemini cancellation and an unconfirmed close can both use code 1000. Retain any partial audio even on error. An immediate client disconnect prevents Dodo from delivering remaining provider audio. If the provider does not confirm shutdown within three seconds, Dodo returns 1011. Check the final usage report before drawing billing conclusions.

## A voice reconnect lost context

Check **Conversation** in the first log after the reconnect. The same session ID groups the calls even if the provider started fresh. For [transcript recovery](/docs/api/gemini-live/#keep-context-after-reconnecting), keep the latest usable checkpoint on your backend, enable transcription and reuse the same route, session ID and end-user identity. A rejected checkpoint can close the socket with code 1008. Check its one-hour expiry and omit any native handle when restoring it. Starting over without either loses earlier context.

## A voice replay cannot start

Use **Replay the whole conversation** or MCP `replay_voice_session` for Gemini Duplex and GPT-Live. Verify that the source has complete timed 16 kHz microphone clips for a single route and listener. Reply audio alone cannot reconstruct a missing microphone track. Enable [microphone recording](/docs/api/gemini-live/#save-audio-for-playback) before the next call.

MCP defaults to live tools. Supply saved function declarations and an isolated handler, or use `"tool_mode":"disabled"` for a microphone-only run. GPT-Live tools also require an explicit `gpt_live_backend` on the experiment. The live route setting does not carry over. If a paid start timed out, check the replay ID before retrying.

## Gemini Live setup fails on an OpenAI step

If the socket closes with code 1008, check the [bridge limits](/docs/api/gemini-live/#switch-to-openai-realtime). Use audio output, function declarations and PCM input. Clear a rejected resumption handle before retrying. For code 1011, [check the failed stage](#live-voice-closes-with-1011).

## Traffic search timed out or lost its connection

Retry **Find requests** with a writer router or a session ID. Search only reads logs. Retrying it cannot start a paid trial.

## A traffic trial is missing a story or its narration

Check that the OAuth grant covers both routers and includes `logs:read`, `logs:read_bodies` and `evals:read`. Try `list_pipeline_sources` with the session ID. Use a successful production text completion with a retained prompt and an available provider connection. Playground requests and unsupported multimodal inputs are excluded. Look for an ElevenLabs call in the same session. A shared session alone cannot prove which narration belongs to a story. Send the writing span as the parent of the speech call to make the link explicit.

To repeat a [traffic trial](/docs/pipeline-experiments/#try-a-new-model-on-real-stories), use `trial_from_traffic` with the saved `experiment_id`. Save and run also need `evals:write`. If the live step has changed, check the current settings and compare again on fresh examples before switching.

## A pipeline draft saves but the run will not start

[Pipeline experiments](/docs/pipeline-experiments/) check estimated spend before dispatch. If a price is missing, check the provider and model ID, then supply verified rates for unpriced stages. If the estimate exceeds the budget, reduce the number of variations or lower the text and speech limits. Check the updated definition with `estimate_pipeline_cost` before running it.

For a missing audio sample, poll `get_pipeline_results` and check the run’s `audio` field. A text-only pipeline produces no WAV. To fetch generated audio over MCP, grant `logs:read_audio` in addition to `evals:read` and `logs:read`.

If a writer fails, reveal the comparison to inspect its error. For HTTP 401 or 403, verify the provider connection and model access. For a timeout, check provider availability before retrying. If the writer returned no text, check the reasoning settings and output token limit. Retrying starts a fresh paid experiment.
