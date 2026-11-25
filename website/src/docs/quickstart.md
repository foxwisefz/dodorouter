---
title: Quickstart (hosted)
navTitle: Quickstart
description: Register, create a router, add a provider key, and send your first request against the hosted service.
section: Get Started
order: 2
---

# Quickstart (hosted)

Send a request through your router, then open its trace to see which provider and model answered. You'll need a provider credential and a DodoRouter account. For a local installation, use your instance's address in place of `https://api.dodorouter.com`. [Self-hosting guide](/docs/self-hosting/).

## 1. Create an account

Go to [api.dodorouter.com/users/register](https://api.dodorouter.com/users/register) and enter your email. DodoRouter uses passwordless, magic-link login: there's no password to set at this step, just an email address and agreement to the Terms of Service.

DodoRouter emails you a one-time login link. Open it and click **Continue to DodoRouter** — this both confirms your account and logs you in. (If you'd rather use a password day-to-day, you can set one later under **Settings**; magic-link login keeps working either way.)

## 2. Create a router

If the hosted service takes you to **Billing**, activate your subscription. Open **New Router** and give the router a name such as `my-agent`. Saving generates a URL slug and a **router API key**. Copy the key from the banner now. You can create another from **API Keys** if you lose it.

In Bash or Zsh, set your router URL, run the `read` command, then paste the key and press Enter. The key stays out of shell history.

```bash
export DODO_ROUTER_URL="https://api.dodorouter.com/r/my-agent"
read -rs DODO_ROUTER_API_KEY && export DODO_ROUTER_API_KEY
```

Replace `my-agent` with the slug on your router page.

## 3. Add a provider API key

On your router, choose **Add a provider key**. Pick the service that will run inference, click **Add Key**, and enter the credential issued by that service. Choose **Continue setup** to return to this router. Your app uses the router API key you saved in step 2.

## 4. Add a routing step

Choose **Add a routing step**, select the provider and model, then save. Under **Routing Chain**, confirm that the step has the provider key you intend to use. One step is enough for a first request. Additional steps run in order when a provider fails.

## Check the URL and key

This command calls DodoRouter directly and uses no model tokens. A `200` response with your router slug in `data[0].id` confirms the URL and key work together.

```bash
curl -i "$DODO_ROUTER_URL/v1/models" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY"
```

For a `401`, check the slug and use an active key for that router. For a `402`, the router owner can check their subscription under **Billing**. [Troubleshooting](/docs/troubleshooting/).

## 5. Send your first request

Choose **Open request example** on your router. **Connect your app** has cURL, Python and Node.js examples for Chat Completions, Responses and Messages. It supplies the full request URL for cURL or the base URL expected by the selected SDK. You can run this Chat Completions example in the same shell.

```bash
curl "$DODO_ROUTER_URL/v1/chat/completions" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "default",
    "messages": [{"role": "user", "content": "Hello!"}]
  }'
```

Look for the assistant's reply in `choices[0].message.content`. The `model` in the response identifies the model that served the request. Your routing chain supplies the model, so the example can send `"default"`.

```json
{
  "choices": [{
    "finish_reason": "stop",
    "index": 0,
    "message": { "content": "Hello! How can I help you today?", "role": "assistant" }
  }],
  "model": "gpt-5.5",
  "usage": { "completion_tokens": 10, "prompt_tokens": 13, "total_tokens": 23,
             "prompt_tokens_details": { "cached_tokens": 0 } }
}
```

Keep the router page open while you run the example. **First response received → View trace** opens that request's provider attempts, timing, usage and cost. If a provider call fails during setup, choose **Inspect failure** to see its trace. You can return to either request later from **Recent Logs**.
