---
title: Route requests through one application URL
navTitle: Application routes
description: Use one base URL for an application and select a router explicitly on each request or WebSocket upgrade.
order: 5.5
---

# Application routes

Use `https://api.dodorouter.com/a/{application_id}` as the shared root for your [application](/docs/dashboard/#applications). Choose the router on every request by sending exactly one `X-Dodo-Route` header with its slug. Authenticate with that router’s existing API key.

For example, a storytelling app might send chat completions to `story-writing`, speech to `narration` and voice traffic to `conversation`. Each call uses the same application URL. Keep one key per route in your application’s secret store. Never send a provider credential.

## Check the connection

Copy the UUID from the dashboard URL `/applications/{application_id}`. The [MCP tool](/docs/agent-access/) `list_routers` also returns application IDs and names for each reachable router. In Bash or Zsh, replace the example UUID and slug. Run the second command, paste the matching router key and press Enter.

```bash
export DODO_APP_URL="https://api.dodorouter.com/a/00000000-0000-0000-0000-000000000000"
read -rs DODO_WRITER_KEY && export DODO_WRITER_KEY

curl "$DODO_APP_URL/v1/models" \
  -H "X-Dodo-Route: story-writing" \
  -H "Authorization: Bearer $DODO_WRITER_KEY"
```

The models response identifies the selected router without making a paid inference request. The same header and key work with `/v1/chat/completions`, `/v1/responses` and the other [proxy paths](/docs/api/). When changing the route, change the key with it.

## Link the calls

Send a shared session ID on all participating routers. The default header is `X-Session-ID`. Set `X-Dodo-Span-ID` on the writer and use that ID as `X-Dodo-Parent-Span-ID` on dependent narration calls. Use [application events](/docs/api/events/) for playback and cancellation. The application URL selects eligible routers. It does not partition a shared router’s traffic between applications.

## Compatibility and errors

The same paths under `/v1`, `/ws` and `/recordings` work under both roots. For [Gemini Live](/docs/api/gemini-live/) and OpenAI Realtime, send the route header during the WebSocket upgrade. The connection keeps its selected route. Use the existing `/r/{router_slug}` root if your SDK cannot send custom headers.

The application path returns HTTP 401 for a missing, repeated or incorrect route header, an unknown application, a router outside the application or a mismatched or revoked key. There is no default route. DodoRouter consumes the header before forwarding. Removing membership prevents new requests through that application path. Revoke the router key separately to disable direct access through the router URL.
