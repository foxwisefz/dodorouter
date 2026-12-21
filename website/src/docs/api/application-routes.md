---
title: Route requests through one application URL
navTitle: Application routes
description: Use one base URL for an application and select a router explicitly on each request or WebSocket upgrade.
order: 5.5
---

# Application routes

Use `https://api.dodorouter.com/a/{application_id}` as the shared root for your [application](/docs/dashboard/#applications). Choose the router on every request by sending exactly one `X-Dodo-Route` header with its slug. Authenticate with one application key across the permitted routes. Existing router keys still work for their own route.

For example, a storytelling app might send chat completions to `story-writing`, speech to `narration` and voice traffic to `conversation`. Each call uses the same application URL. Store the key on your server. Never send a provider credential.

## Application keys

Open **Application keys** in your application and name the key after its caller. Select either **All current and future routes** or a specific set of routes. Choose **Create key** and copy it immediately. DodoRouter stores a hash and a short identifying prefix. The secret appears once.

An application key works under its own `/a/{application_id}` URL or a permitted route’s dedicated `/r/{router_slug}` URL. The legacy unscoped endpoint still requires a router key. Every new request or WebSocket upgrade checks the current route membership. A restricted key follows route IDs, so removing a route cuts access and restoring the same route restores access. Revoke a key to permanently stop new requests. Revocation does not terminate established WebSockets. To rotate a key, deploy a replacement before revoking the old key.

## Check the connection

Copy the UUID from the dashboard URL `/applications/{application_id}`. The [MCP tool](/docs/agent-access/) `list_routers` also returns application IDs and names for each reachable router. In Bash or Zsh, replace the example UUID and slug. Run the second command, paste the application key and press Enter.

```bash
export DODO_APP_URL="https://api.dodorouter.com/a/00000000-0000-0000-0000-000000000000"
read -rs DODO_APP_KEY && export DODO_APP_KEY

curl "$DODO_APP_URL/v1/models" \
  -H "X-Dodo-Route: story-writing" \
  -H "Authorization: Bearer $DODO_APP_KEY"
```

The models response identifies the selected router without making a paid inference request. The same header and key work with `/v1/chat/completions`, `/v1/responses` and the other [proxy paths](/docs/api/). Change only the route header to reach another permitted route with the same application key.

## Link the calls

Send a shared session ID on all participating routers. The default header is `X-Session-ID`. Set `X-Dodo-Span-ID` on the writer and use that ID as `X-Dodo-Parent-Span-ID` on dependent narration calls. Use [application events](/docs/api/events/) for playback and cancellation. The application URL selects eligible routers. It does not partition a shared router’s traffic between applications.

## Compatibility and errors

The same paths under `/v1`, `/ws` and `/recordings` work under both roots. For [Gemini Live](/docs/api/gemini-live/) and OpenAI Realtime, send the route header during the WebSocket upgrade. The connection keeps its selected route. If your SDK cannot send custom headers, use the dedicated `/r/{router_slug}` root with the same application key. Omit `X-Dodo-Route` on that root. A conflicting or repeated route header with an application key returns HTTP 401. The key identifies the application on dedicated URLs.

The application path returns HTTP 401 for a missing, repeated or incorrect route header, an unknown application, a router outside the application or a mismatched or revoked key. There is no default route. DodoRouter consumes the header before forwarding. Removing membership prevents new requests with that application key on both URL forms. Revoke the router key separately to disable direct access through the router URL.
