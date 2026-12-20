---
title: Review routing changes
description: Choose your primary model, check a fallback, compare routing changes before applying and restore a previous chain.
section: Dashboard
order: 13
---

# Review routing changes

Open **Routing**, select a router and find **Primary model and fallbacks**. Your app sends a **router key** to DodoRouter. Each step uses its own **provider key** to reach a model. [Send your first request](/docs/quickstart/).

## Choose a model and key

1. Select **Choose primary** or **Add fallback**. Select the provider, plan, connection and model, then choose **Add to draft**.
2. Choose the connection explicitly, even if only one matches. Editing preserves an existing compatible assignment. Check the health warning before applying a change. If no connection exists, you can stage an unassigned step. Older Z.ai and Moonshot routers can still use their router-specific legacy credentials in this state. No other provider account is automatically substituted.
3. Drag a step number or use its arrows to reorder the chain. The first model is **Primary**. Later models are fallbacks for eligible failures. **Skip fallback on context overflow** stops the chain when a recognized context limit is exceeded.
4. Compare **Live** and **Draft**, including the key, model overrides and overflow policy. Choose **Apply changes** to publish the entire draft together, or **Discard draft** to reload the live configuration.

A draft lives in the open page. Leaving, reloading or losing the connection can discard it. The current chain keeps serving traffic while you edit. If another editor publishes first, discard your draft and start from their version. Removing the last step leaves the router unable to serve model requests.

## Test the route

For a saved step with a matching key, **Test in Playground** opens that model and provider connection. Sending a message may incur charges. The Playground tests that target individually. To exercise the whole chain, use **Connect your app** and inspect the request's **Trace**.

List prices show input and output costs per million tokens when a comparable model is available. A subscription can have a different actual charge. Check traffic and error indicators for the saved steps over the last 24 hours.

## Restore a previous chain

Expand **Routing history** to see up to ten configurations from before your latest routing editor changes. Choose **Restore** next to the desired version. Review the draft and choose **Apply changes**. This also saves the configuration you're replacing, so you can undo a restore.

History references provider keys by ID. It never stores the secret or recreates a deleted key. If a key has become unavailable, choose a compatible replacement. The router name, session header, client keys and provider credentials are managed separately.
