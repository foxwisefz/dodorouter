---
title: Quickstart (hosted)
navTitle: Quickstart
description: Verify your application URL and key, send a first request, and follow that request into its provider trace.
section: Get Started
order: 2
---

# Send your first request

You'll need an email address and a credential for the model provider you want to call. These steps use the hosted service. On a self-hosted instance, use your own origin throughout. [Self-hosting guide](/docs/self-hosting/).

## 1. Create an account

Register with your email, open the sign-in link and choose **Continue to DodoRouter**. If you arrive at **Billing**, activate the subscription to access the hosted dashboard. [Create an account](https://api.dodorouter.com/users/register).

## Guided setup

Your first visit creates **My application**. Open it and choose **Set up a route** or [open guided setup](https://api.dodorouter.com/setup). If you have multiple applications, choose one before adding a route.

1. Choose a saved connection, save a new provider key or connect ChatGPT with the device code.
2. Choose a text model from the catalog or enter the provider’s exact model ID.
3. Name the task, such as Story writing. **Create route** saves your route and primary model.
4. Your first route issues an application key restricted to that route. Copy it before leaving and store it in your secret manager. Additional routes issue no new credentials. To test one, paste an authorized key or open [Application keys](/docs/api/application-routes/#application-keys) in a new tab to issue one.
5. Choose **Send test request** to send a short prompt through the live route. Your provider may charge you. Creating the route alone sends no inference request.

The result shows the model, latency and estimated charge when available. Choose **Inspect the trace** to follow the provider attempt or diagnose a failure. The test uses Chat Completions, or Responses for a ChatGPT connection. Use the integration links to connect your application.

After a successful guided test, choose Claude Code, Codex or the OpenAI SDK. **Copy settings** uses your single-route URL and leaves the key out of the snippet. Set it in your environment before launching the client.

## 2. Connect your application

If you skipped guided setup, choose **Routing → Add route**, name the task and save it. Copy the application key shown for your first route. Use **Application keys** to grant explicit access to additional routes with a new key. Application keys work with both the shared application URL and the dedicated URLs of authorized routes.

Copy your application URL and the route slug from **Routing**. In Bash or Zsh, replace the example values below. Paste the application key at the blank prompt and press Enter. The shell hides the key as you type.

```bash
export DODO_ROUTER_URL="https://api.dodorouter.com/a/YOUR_APPLICATION_ID"
export DODO_ROUTE="story-writing"
read -rs DODO_ROUTER_API_KEY && export DODO_ROUTER_API_KEY
```

Keep this terminal open. Each example adds the endpoint path to the application URL.

## Check the URL and key

You can verify authentication before configuring a provider. This call uses zero model tokens.

```bash
curl -sS -i "$DODO_ROUTER_URL/v1/models" \
  -H "X-Dodo-Route: $DODO_ROUTE" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY"
```

Look for HTTP `200` and your slug in `data[0].id`. If you get `401`, check that the key is active in **Application keys** and has access to the selected route. For `402`, the application owner can check **Billing**.

## 3. Add a provider API key

If guided setup already configured your primary model, skip to step 5. Otherwise, open the route and choose **Add a provider key**. Select the provider and enter the credential issued by that provider. Choose **Continue setup** to return to the route.

## 4. Choose a primary model

Choose **Add a routing step**, select the provider, connection and model, then choose **Add to draft**. Under **Primary model and fallbacks**, check the assigned provider key and choose **Apply changes**. [Review routing changes](/docs/routing-changes/). One model is enough to start. Choose **Add fallback** to try another model on failure.

## 5. Send your first request

Send a short message from the same terminal. This call runs inference through the configured provider.

```bash
curl -sS -i "$DODO_ROUTER_URL/v1/chat/completions" \
  -H "X-Dodo-Route: $DODO_ROUTE" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "default",
    "messages": [{"role": "user", "content": "Reply with the word pong."}]
  }'
```

On success, you'll see HTTP `200`, the assistant's answer in `choices[0].message.content`, and the serving model in `model`. Your route supplies the model for `"default"`. To make this call from your app, set the same application URL, key and route header in your client library. [Python and Node.js SDK examples](/docs/api/sdks/).

## Inspect this request

Keep the route page open while sending the request. Choose **View trace** after the first successful response or **Inspect failure** after a provider error. The trace shows each provider attempt in order.

To open that same request later, copy the `x-request-id` response header from the terminal. While signed in, open `https://api.dodorouter.com/logs/REQUEST_ID?tab=trace` with that ID. On a self-hosted instance, use the dashboard origin.

If the response says **No routing configured**, add a step and retry. If the trace shows a failed provider attempt, inspect its status and response body, then check the key and model on that step. [Troubleshoot a request](/docs/troubleshooting/).

## Try another model on your own examples

Replace the connection check with a few representative prompts you can share with both providers. Keep prompt capture enabled for the examples you want to replay. For a conversation that spans routes, [send a shared session ID and link related calls](/docs/api/events/).

Open **Experiments → New experiment** and choose a captured request. Check the proposed writer, examples and spending limit. A preview makes no provider calls. Running the comparison can incur charges for both writers and any narration.

Vote before revealing the writers. Check the number of matched examples, wait and list cost. A single win is a reason to test more examples. [Plan a blind comparison](/docs/pipeline-experiments/) or [review an eligible routing change](/docs/routing-changes/).

To inspect your coding tool’s own requests separately, [connect a coding client](/docs/integrations/).
