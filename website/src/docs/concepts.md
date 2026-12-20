---
title: Core Concepts
description: Applications, named routes, optional fallbacks, application and provider keys, plan types, reasoning effort, sessions, recordings, and logs.
section: Core Concepts
order: 4
---

# Core concepts

<a id="routers"></a>

## Applications and routes

Create an application for each product. Give each job a route, such as `conversation`, `story-writing` or `narration`. Use [one application key and base URL](/docs/api/application-routes/) with the route slug in `X-Dodo-Route`. A client that cannot set custom headers can use the dedicated route URL. The API and MCP call a route a router.

Connect related calls with a shared session ID and parent or cause IDs. **Live flow** displays observed traffic and confirmed links without a pipeline definition.

## Routing steps & fallback

Each routing step specifies a provider, a model and the provider key to use. A step can also set temperature, maximum output tokens and reasoning effort. The router selects the model for each attempt from that chain. Send `"model": "default"` when a client requires a model name.

For example, if the first provider returns a rate limit and the second answers, the client receives a successful response. Logs marks the request **Recovered** and its Trace shows both attempts. An error eligible for fallback advances to the next configured step. An error that stops the chain, or exhaustion of its steps, ends the request.

By default a recognized context overflow can fall back to a model with a larger context window. Enable **Skip fallback on context overflow** on the router to stop at that error instead. [Inspect request outcomes](/docs/dashboard/#dashboard).

<a id="provider-keys-vs-router-api-keys"></a>

## Credentials

| Credential | Where it is used | What it grants |
| --- | --- | --- |
| Application key | Create under **Routing → Application keys**. | Send traffic to authorized routes in one application. |
| Legacy route key | Your client sends it to the router URL. Create or revoke keys under **Settings → Legacy route keys**. | Send requests through that router and manage its recording window. |
| Provider key | Add the credential from the inference provider under **Provider connections** and assign it to a routing step. | DodoRouter can call that provider on your behalf. |
| MCP OAuth authorization | Approve a connected agent at `/mcp` in the browser. | The agent can use the tools permitted by the scopes you approved. [Agent access](/docs/agent-access/). |

A router can have a named key for each client. To rotate one, create a replacement, update the client, verify the connection, then revoke the old key. [Check a router URL and key](/docs/quickstart/#check-the-url-and-key).

## Plan types: standard vs. coding subscriptions

z.ai and Moonshot (Kimi) both offer a flat-rate "coding" subscription plan alongside their regular pay-as-you-go API, each with its own base URL and, for cost tracking, $0 marginal per-token pricing. When adding a routing step for these providers, you'll see both a standard key option and a "coding" one; pick whichever matches the credential you added on the Providers page.

## Reasoning effort

Reasoning models expose "how hard to think" differently per provider — a string like `reasoning_effort` for OpenAI, a token budget for Anthropic extended thinking, a thinking budget for Gemini, or a plain on/off toggle for DeepSeek/z.ai/Moonshot-style models. Set a canonical level per routing step — `none, minimal, low, medium, high, xhigh, max` — and DodoRouter translates it into whatever the upstream provider actually expects. If your client already sends its own reasoning parameter in the request, that always wins over the routing step's default.

## Sessions

Give related calls the same `X-Session-Id` to see their combined cost, tokens, latency and request history. For example, use one ID for the turns of a support conversation or the steps in a batch job. Add `X-Session-Name` to give the session a readable name.

If your client already sends a conversation ID, configure the router's session header to match. With a custom header such as `x-job-id`, send the display name in `x-job-id-name`. [Session and recording views](/docs/dashboard/#sessions-recordings).

## Recordings

A recording groups a router's requests by a start and stop time. Use a session to follow one conversation across time. Use a recording to capture a whole workload, including calls from different sessions. Start and stop a capture on the application’s **Conversations → Saved collections → Request captures** page or through its [Recordings API](/docs/api/recordings/).

An evaluation can replay a sample from a recording against candidate models. [Compare models on real requests](/docs/evaluations/).

## Logs & replay

Open a request in **Conversations → Search requests** to see its outcome, provider attempts, timing and any recorded usage or bodies. Large bodies can be truncated, and the detail page indicates when data is unavailable. If the stored request is replayable, **Replay** lets another model answer it and compares the responses. A replay makes a new provider call.
