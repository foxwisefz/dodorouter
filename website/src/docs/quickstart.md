---
title: Quickstart (hosted)
navTitle: Quickstart
description: Verify your router URL and key, send a first request, and follow that request into its provider trace.
section: Get Started
order: 2
---

# Send your first request

You'll need an email address and a credential for the model provider you want to call. These steps use the hosted service. On a self-hosted instance, use your own origin throughout. [Self-hosting guide](/docs/self-hosting/).

## 1. Create an account

Register with your email, open the sign-in link and choose **Continue to DodoRouter**. If you arrive at **Billing**, activate the subscription to access the hosted dashboard. [Create an account](https://api.dodorouter.com/users/register).

## Guided setup

Choose **Send your first request** on the empty dashboard or [open guided setup](https://api.dodorouter.com/setup).

1. Choose a saved connection, save a new provider key or connect ChatGPT with the device code.
2. Choose a text model from the catalog or enter the provider’s exact model ID.
3. Name the router. **Create router** creates the router, its default client key and the primary routing step together.
4. Copy the router key before leaving or refreshing. Store it in your application’s secret manager. If you lose it, create a replacement under **Router keys** and revoke the original.
5. Choose **Send test request** to send a short prompt through the live router. Your provider may charge you. Creating the router alone sends no inference request.

The result shows the model, latency and estimated charge when available. Choose **Inspect the trace** to follow the provider attempt or diagnose a failure. The test uses Chat Completions, or Responses for a ChatGPT connection. Use the integration links to connect your application.

If you prefer to configure the router manually and test from your terminal, continue below.

After a successful guided test, choose Claude Code, Codex or the OpenAI SDK. **Copy settings** uses your router URL and leaves the key out of the snippet. Set it in your environment before launching the client.

## 2. Create a router

Choose **New Router**, give it a name and save. Copy the **router API key** from the one-time banner. This is the secret your app sends to DodoRouter. You can issue another under **Router keys**.

In Bash or Zsh, replace `my-agent` with the slug shown on your router. Run these commands, paste the key at the blank prompt and press Enter. The shell hides the key as you type.

```bash
export DODO_ROUTER_URL="https://api.dodorouter.com/r/my-agent"
read -rs DODO_ROUTER_API_KEY && export DODO_ROUTER_API_KEY
```

Keep this terminal open. `DODO_ROUTER_URL` ends at the slug. Each example adds the path its client needs.

## Check the URL and key

You can verify authentication before configuring a provider. This call uses zero model tokens.

```bash
curl -sS -i "$DODO_ROUTER_URL/v1/models" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY"
```

Look for HTTP `200` and your slug in `data[0].id`. If you get `401`, check that the key is active under **Router keys** for the router named in the URL. For `402`, the router owner can check **Billing**.

## 3. Add a provider API key

On the router page, choose **Add a provider key**. Select the provider and enter the credential issued by that provider. Choose **Continue setup** to return to the router.

## 4. Add a routing step

Choose **Add a routing step**, select the provider and model, then choose **Add to draft**. Under **Primary model and fallbacks**, check the assigned provider key and choose **Apply changes**. [Review routing changes](/docs/routing-changes/). One step is enough to start. Add more to try other providers on failure.

## 5. Send your first request

Send a short message from the same terminal. This call runs inference through the configured provider.

```bash
curl -sS -i "$DODO_ROUTER_URL/v1/chat/completions" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "default",
    "messages": [{"role": "user", "content": "Reply with the word pong."}]
  }'
```

On success, you'll see HTTP `200`, the assistant's answer in `choices[0].message.content`, and the serving model in `model`. Your routing step supplies the model for `"default"`. To make this call from your app, use the same key with a client library. [Python and Node.js SDK examples](/docs/api/sdks/).

## Inspect this request

Keep the router page open while sending the request. Choose **View trace** after the first successful response or **Inspect failure** after a provider error. The trace shows each provider attempt in order.

To open that same request later, copy the `x-request-id` response header from the terminal. While signed in, open `https://api.dodorouter.com/logs/REQUEST_ID?tab=trace` with that ID. On a self-hosted instance, use the dashboard origin.

If the response says **No routing configured**, add a step and retry. If the trace shows a failed provider attempt, inspect its status and response body, then check the key and model on that step. [Troubleshoot a request](/docs/troubleshooting/).

You can now use these same environment variables with a coding client. [Connect a coding agent](/docs/integrations/).
