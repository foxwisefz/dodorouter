---
title: Router health, incidents and spend
navTitle: Router health
description: Spot unusual traffic, inspect failed and recovered requests and compare spending across periods.
section: Dashboard
order: 14
---

# Router health, incidents and spend

In [Costs → Route performance](/docs/dashboard/#route-performance), choose **All routes** to compare your routers over one hour, 24 hours, seven days or 30 days. Select a router name to open its overview for the same time window. The figures refresh every five seconds and cover completed proxy requests. Playground and evaluation traffic stay separate.

## Read the health signal

The overview puts routers needing attention first. The signal describes observations in the selected period. An earlier failure can remain visible after service recovers.

- **Delivery failures** means at least one request failed. Check how many requests were delivered out of the total. Successful fallback counts toward delivery.
- **Unusually quiet** means no completed requests in the past 15 minutes despite at least ten in the same 15-minute interval on each of the previous seven days, in UTC. The signal takes precedence over older failures because it describes current silence. Check **Inspect history** before assuming an outage. A planned pause can look the same.
- **Slower responses** means p95 latency rose by at least 30% and at least 200 ms compared with the immediately preceding period of equal length. Both windows need at least 20 measured requests. The p95 is the interpolated 95th percentile of recorded total request durations.
- **Fallbacks recovered** means at least one response needed another attempt and all requests were delivered.
- **All delivered** means every request succeeded directly. **No traffic** means there were no completed requests in the window and no unusual silence signal.

## Investigate an incident

**Overview → Recent incidents** shows up to eight groups from the last 24 hours across the application's routes. Choose **Investigate** to see the [affected conversations and requests](/docs/investigate/#start-with-an-incident). The window includes the first and last affected requests. Later issues do not extend a saved link. Removing the route from the application or losing access makes that link unavailable.

### Route performance

The eight most recent incident groups appear under **Incidents**. Each group spans a router's first to last consecutive issues, starting a new group after a gap of more than ten minutes between failures or recoveries. A single issue can form its own group. Groups cover the selected window only, so a longer incident can continue outside the displayed period.

Expand a group to compare affected requests with all traffic during that interval. Latency and metered spend describe the whole interval. The group does not estimate the extra time or cost caused by the issue. A shared provider or HTTP status comes from the first recorded attempt when available, with final details as a fallback for failed requests. Different causes can overlap in time.

Choose **Inspect affected requests** to see the failed and recovered requests in that exact interval. Open an individual trace to check each provider's response. A quiet period after an incident alone cannot establish recovery.

## Understand a spending change

Choose one router to compare the current window with the immediately preceding window of equal length. **What changed in spend?** ranks the three largest absolute changes by final provider and model, including models that appeared or disappeared. Use request and token counts to distinguish volume changes from price or workload changes. Select a model to inspect its requests across both periods.

**Actual** uses estimated metered spend. **List price** compares the same requests at API rates when recorded. A missing price makes the period total unknown on that basis and suppresses the comparison. Per-delivery cost divides total spend, including any failed attempts reflected in the request totals, by the number of delivered requests. Compare the cache hit rate against the previous period to check whether input reuse also changed.

## Read the spend analysis

When both periods have complete prices, the dashboard splits their difference into estimates. The order matters.

1. **Volume** applies the previous period's average request cost to the change in request count.
2. **Model mix** holds current volume fixed and substitutes the actual number of requests to each provider and model. Each uses its previous average cost per call. A new model uses its current average.
3. **Input length** measures how much average input grew or shrank at the previous blended input price for that provider and model.
4. **Cache use** captures how the balance of fresh input, cache reads and writes changed the blended price at today's input volume.
5. **Other per-call costs** covers output, pricing changes, and costs that cannot be separated reliably.

The last three components describe the remaining within-model change. Their sum with volume and model mix matches the overall difference before rounding. The estimates describe patterns in recorded spend. A model's average can change when users bring it different tasks.

Input and cache estimates require at least 20 comparable calls per provider and model in **each** period, recorded text usage and cache reads, and catalog pricing that reproduces each period's recorded group total within storage precision. Input counts follow the provider conventions on each request before aggregation. On the actual basis, every call in the group must have positive metered spend equal to list cost. Expand **How these estimates work** to see how much traffic qualifies.

### Check a cache opportunity

If the share of input served from cache falls by at least ten percentage points, the dashboard may show a conditional saving for the strongest qualifying model. This requires cheaper cache reads and comparable metered calls. It prices enough fresh input as cache reads to return to the previous read share, capped by the available fresh input. It holds cache writes and other costs fixed.

Follow **Compare requests and inspect cache evidence**. Check recent logs against earlier calls for changes to stable instructions, tool order or conversation prefixes. A different workload, cache expiry or provider policy can also explain a decline. Actual savings depend on how much input can be reused.

### Interpret the monthly equivalent

The 30-day amount scales the selected window to 720 hours at the same usage and prices. It appears only for windows of at least 24 hours, with 20 or more fully priced requests and activity spanning at least half the window. The same factor applies to eligible cache opportunities. Seasonal changes, future workloads and fixed subscription charges are outside this estimate.

### Find unusually high costs

Select **Find unusually high costs** for a snapshot on the current price basis. A request is compared with other priced requests for the same provider and model in the router. Session totals use all fully priced sessions on that router. Only requests inside the selected window contribute, even when a session spans several days.

Each comparison requires at least 20 priced examples with a positive median. The snapshot shows up to three requests and three sessions costing at least three times their median. Open a result to inspect token usage, context and routing details. Use **Recheck high costs** to update the snapshot.
