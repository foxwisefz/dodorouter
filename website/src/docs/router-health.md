---
title: Router health, incidents and spend
navTitle: Router health
description: Spot unusual traffic, inspect failed and recovered requests and compare spending across periods.
section: Dashboard
order: 14
---

# Router health, incidents and spend

On the [dashboard](/docs/dashboard/), choose **All routers** to compare your routers over one hour, 24 hours, seven days or 30 days. Select a router name to open its overview for the same time window. The figures refresh every five seconds and cover completed proxy requests. Playground and evaluation traffic stay separate.

## Read the health signal

The overview puts routers needing attention first. The signal describes observations in the selected period. An earlier failure can remain visible after service recovers.

- **Delivery failures** means at least one request failed. Check how many requests were delivered out of the total. Successful fallback counts toward delivery.
- **Unusually quiet** means no completed requests in the past 15 minutes despite at least ten in the same 15-minute interval on each of the previous seven days, in UTC. The signal takes precedence over older failures because it describes current silence. Check **Inspect history** before assuming an outage. A planned pause can look the same.
- **Slower responses** means p95 latency rose by at least 30% and at least 200 ms compared with the immediately preceding period of equal length. Both windows need at least 20 measured requests. The p95 is the interpolated 95th percentile of recorded total request durations.
- **Fallbacks recovered** means at least one response needed another attempt and all requests were delivered.
- **All delivered** means every request succeeded directly. **No traffic** means there were no completed requests in the window and no unusual silence signal.

## Investigate an incident

The eight most recent incident groups appear under **Incidents**. Each group spans a router's first to last consecutive issues, starting a new group after a gap of more than ten minutes between failures or recoveries. A single issue can form its own group. Groups cover the selected window only, so a longer incident can continue outside the displayed period.

Expand a group to compare affected requests with all traffic during that interval. Latency and metered spend describe the whole interval. The group does not estimate the extra time or cost caused by the issue. A shared provider or HTTP status comes from the first recorded attempt when available, with final details as a fallback for failed requests. Different causes can overlap in time.

Choose **Inspect affected requests** to see the failed and recovered requests in that exact interval. Open an individual trace to check each provider's response. A quiet period after an incident alone cannot establish recovery.

## Understand a spending change

Choose one router to compare the current window with the immediately preceding window of equal length. **What changed in spend?** ranks the three largest absolute changes by final provider and model, including models that appeared or disappeared. Use request and token counts to distinguish volume changes from price or workload changes. Select a model to inspect its requests across both periods.

**Actual** uses estimated metered spend. **List price** compares the same requests at API rates when recorded. A missing price makes the period total unknown on that basis and suppresses the comparison. Per-delivery cost divides total spend, including any failed attempts reflected in the request totals, by the number of delivered requests. Compare the cache hit rate against the previous period to check whether input reuse also changed.
