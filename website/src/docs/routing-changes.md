---
title: Review routing changes
description: Choose your primary model, check a fallback, compare routing changes before applying and restore a previous chain.
section: Dashboard
order: 13
---

# Review routing changes

Open **Routing**, select a router and find **Primary model and fallbacks**. Your app sends a **router key** to DodoRouter. Each step uses its own **provider key** to reach a model. [Send your first request](/docs/quickstart/).

## Ship a challenger

Open **Experiments** in the application, finish a [blind comparison](/docs/pipeline-experiments/) and reveal the results. For a recommended writer, select **Review routing change**. Compare the proposed settings with production, including any change of connection. Check the number of paired votes, measured wait and estimated list cost. A preference based on a handful of examples may change with more traffic.

For a shared route, check every application listed. **Apply to production** affects new requests from all of them. Existing connections continue. Leaving the page leaves production untouched. If the evidence, connections or route have changed, reload and review the decision again. A changed baseline requires a fresh trial.

The applied change saves the experiment and run references and the paired results at confirmation. Later votes can change the experiment summary while the saved decision stays the same.

## Check production impact

Open **Routing → Change history** in the application. Choose a change to see its source, changed settings and production traffic. This history covers published step and overflow drafts, experiment decisions, applied evaluations and rollbacks. Separate changes to speech credentials, prompts, client keys or application code are outside the snapshot.

**Refresh impact** after traffic comes in. The report compares equal periods before and after the change, bounded by elapsed time, 24 hours and the nearest recorded changes on that route. Each period includes its start and excludes its end. Open **Logs** on either side to inspect the requests.

- Failed and fallback percentages use all production proxy requests. Their differences are in percentage points (pp).
- Median time to first byte uses timed, served responses. It measures a different milestone from first playable audio.
- Mean estimated list cost uses priced requests. Check coverage before comparing. The relative change for cost and time requires a positive baseline.

The report uses log time. Some requests can start before a window and finish inside it. Traffic mix, provider conditions and other application changes can affect these numbers. They cannot establish what caused a difference.

## Roll back a live change

Choose **Review rollback**, check the reverse diff and affected applications, then choose **Roll back production**. This creates another history entry. If a newer change exists, the settings have drifted or the old connection is unavailable, the rollback cannot overwrite production. Earlier snapshots without a recorded result cannot verify a live configuration. Use the route editor to prepare a new draft in those cases.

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
