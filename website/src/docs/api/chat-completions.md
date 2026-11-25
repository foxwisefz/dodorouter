---
title: Chat Completions (OpenAI format)
navTitle: Chat Completions
description: Send an OpenAI-compatible chat request, read the assistant message, and handle streaming output and errors.
order: 6
---

# Chat Completions (OpenAI format)

`POST /r/{router_slug}/v1/chat/completions`

Send a JSON `messages` array. A user message with text is enough to exercise the routing chain. The examples use the router URL and key from the [API reference](/docs/api/#base-url-authentication).

```bash
curl "$DODO_ROUTER_URL/v1/chat/completions" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{
    "model": "default",
    "messages": [{"role": "user", "content": "Reply with pong."}]
  }'
```

For a text answer, read `choices[0].message.content`. For a tool call, inspect `choices[0].message.tool_calls` and send the tool result in the next request using the matching `tool_call_id`. Model support for tools and other options depends on the provider that serves the request.

A completed text response includes fields like these. Token counts and model names vary.

```json
{
  "choices": [{"index": 0, "message": {"role": "assistant", "content": "pong"}, "finish_reason": "stop"}],
  "model": "gpt-5.5",
  "usage": {"prompt_tokens": 13, "completion_tokens": 5, "total_tokens": 18}
}
```

With the OpenAI SDK, use `$DODO_ROUTER_URL/v1` as the base URL and call `chat.completions.create`. For retries of a non-streaming request, reuse its idempotency key. [Python and Node.js examples](/docs/api/sdks/) · [Retry behavior](/docs/api/#idempotency).

## Streaming

Set `stream` to `true`. The `-N` switch lets cURL print SSE data as it arrives.

```bash
curl -N "$DODO_ROUTER_URL/v1/chat/completions" \
  -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"default","stream":true,"messages":[{"role":"user","content":"Reply with pong."}]}'
```

Read successive `data:` entries. Append text from `choices[0].delta.content` and accumulate any tool-call argument fragments. The terminal marker is `data: [DONE]`. A failure before output can return an HTTP error with a JSON body. If all remaining attempts fail after the stream opens, a `data:` entry carries an `error` object before `[DONE]`. A client should check for that object before treating the stream as successful.
