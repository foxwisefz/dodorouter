---
title: Dashboard Guide
description: A tour of every page in the DodoRouter web dashboard.
section: Dashboard
order: 11
---

# Dashboard guide

Everything below lives in the left sidebar once you're logged in.

## Dashboard

Choose a router and a time window of one hour, 24 hours, seven days or 30 days. The overview refreshes every five seconds.

**Request outcomes** shows how many client requests received a successful response, alongside the total for that window. **Served directly** means the first attempt succeeded. **Recovered by fallback** means a later attempt delivered the response. Both count toward the delivery rate. **Failed** means the request ended in an error. Select any outcome to see its requests. When the window has no requests, **View request history** opens the same router across all time.

**Latest requests** shows up to four completed requests in the selected window. Open a failed or recovered request to inspect its **Trace**, or choose **View all** for the full list. **Back** returns to the router and window you were investigating. Below the requests, you can compare spend, latency, token usage and caching, then inspect providers, models, sessions and the routing chain.

The end-user spending table shows requests, tokens and spend for the selected router and time range. Switch between metered cost and API list price, or look up a specific customer by their exact ID. Requests without an identifier appear under **Unattributed**. A user’s spend shows **Unknown** if any request in that group lacks a price on the selected basis. The request detail page also shows the recorded user ID. [Tag requests with an end user](/docs/api/#track-usage-by-application-user).

## Routers

Open a router to configure its **Routing Chain**, connect your app and inspect recent requests. **Router setup** shows the next action. It sends you to Providers when a key is missing, opens the routing-step editor, or points to the exact step that needs a key. **Continue setup** brings you back from Providers.

In **Connect your app**, choose the API format and client. Copy the request URL for cURL or the SDK base URL for Python or Node.js. Set `DODO_ROUTER_API_KEY` to an active key for this router and run the example. **Check your URL and key** gives you a terminal command that verifies authentication with zero model tokens. [First-request walkthrough](/docs/quickstart/).

Keep the page open to follow **Inspect failure** or **View trace** directly to your request. The final setup milestone requires a successful client request, including one served by a fallback. Playground turns, evaluations and dashboard replays are tracked separately.

You can add, edit and reorder routing steps here, choose the key for each step, and configure context-overflow behavior. When you change a step's provider or plan, check the key shown for that selection. If you have no matching key, setup points you back to Providers.

## Providers

Add/rename/delete provider API keys, grouped by provider. Each key shows a live status badge — verified valid (green), invalid (red), out of quota (amber), or not-yet-verified (click to check) — so a routing step referencing a broken key is visibly flagged before you find out the hard way in production.

## API Keys

Each router card shows its endpoint URL and active API keys, with names, masked prefixes, and creation dates. Use **Create key** to add a key for another client without interrupting existing clients. Copy the secret immediately: it is shown only once. **Revoke** disables just the selected key after confirmation. To rotate safely, create a replacement, update the client, then revoke the old key. Activity counts apply to the whole router, across all its keys.

## Agent Activity

What coding agents connected over [MCP](/docs/agent-access/) have been doing with your traffic. There is nothing to create here — agents connect over OAuth and you approve them in the browser — so the page is the record: which agents are connected, how many calls each made, which of them actually read prompt and response text, and every individual call filterable by allowed / denied / errored. Refused calls are recorded too, which is what makes the page worth reading.

## Logs

Request timestamps use your browser's local timezone in the router's recent
logs, the Requests list, dashboard recent requests, session and recording logs,
and replay comparisons. Hover over a timestamp for the full local date, time
and timezone. Live updates use the same timezone. Before JavaScript connects,
the fallback is explicitly labelled UTC; stored and API timestamps remain UTC.

Combine **Router**, **Time range**, **Status** and **Favorites only** to investigate live proxy traffic. The list shows up to 100 requests and the total number of completed requests matching your filters. When requests are still running, the header shows how many visible rows are in flight. With a router selected, **Failed or recovered** also shows which providers and models were involved. The URL preserves your filters so you can bookmark the view or return to it after inspecting a request. Use the star on a row to save it.

Failed and recovered requests open directly to their **Trace**. Requests served directly open to **Conversation**. Each detail page also includes raw request and response JSON, timing, cost, and a **Replay** action to compare another model’s result. When a provider stops mid-response and the next one continues the stream, the failed attempt is labeled **mid-stream handoff** and shows the partial text already sent to the client. In-flight rows show the backup step as it takes over.

The log page also shows a **Context breakdown**: input tokens bucketed by what the context was made of — system prompt, tool definitions, history, tool results (split per tool), pasted file contents — and how much of each sat in the cacheable prefix. "Tool results are 60% of this request's tokens, mostly one `Read`, and they sit after the cache breakpoint" is the sentence that tells you what to trim. Shares are allocated pro-rata against the billed total (no provider publishes its tokenizer), so trust the percentages and treat per-bucket absolutes as estimates. The same breakdown rides `get_log` and, summed per session, `get_session` on [agent access](/docs/agent-access/).

## Sessions & Recordings

New request logs also show **Cache evidence**: for example, “User message 12 changed,” “Tools changed at item 3,” or “Shared prefix unchanged; provider reported zero cache reads.” The session cache warning includes the same explanation for its first diverging turn. These observations use keyed structural signatures of the final provider payload, computed before truncation, so they remain useful even when request bodies are unavailable. Appending conversation messages is normal growth, not a prefix change.

Comparison uses the latest earlier-starting successful request already recorded in the same router and session, even when requests finish out of order. The explanation includes how many previous messages match, whether tools and the system prompt stayed the same, whether the provider key changed, and the time since the previous attempt completed. Model/provider/key/endpoint changes make that baseline incompatible. An observed change can explain lost reuse, but does not prove which tokens the provider could cache. A uniform explicit requested TTL and overlapping request times support **likely expiry** and **possible race** explanations only when the baseline reported cache reads or writes; provider shard and actual expiry are unavailable. Missing usage is shown as unreported, not a zero-read miss. Old logs have no signatures and cannot be backfilled without the original full outbound payload.

Reached from a router's page. [Sessions](/docs/concepts/#sessions) group requests by your `x-session-id` header; [Recordings](/docs/concepts/#recordings) are explicit start/stop capture windows started from the dashboard or the [recordings API](/docs/api/#endpoints). Both give you a scoped log list with their own stat tiles (requests, tokens, avg latency, success rate).

A recording's page also carries **Benchmark this recording**: one click turns the capture into an [evaluation](#evaluations) whose source set is the recording's replayable requests — evenly sampled across the capture when more than 20 qualify, so the sample isn't biased toward how a session starts. Benchmarks created this way are listed back on the recording's page, so the capture and the verdicts measured on it stay together.

## Evaluations

**Evaluations** (in the sidebar) benchmarks candidate models against requests your router actually served: each candidate model re-answers the source request(s), a judge model you pick scores every answer against your rubric, and the results page ranks candidates by average score, consistency (std dev), latency and cost — including a quality-versus-price scatter with the Pareto frontier marked.

Start one from any log page ("Evaluate"), from a recording ("Benchmark this recording" — the strongest basis, since the sample is production traffic nobody hand-picked), or let a connected coding agent drive the whole loop over [agent access](/docs/agent-access/). A benchmark built on several source logs aggregates its ranking across all of them, so the score answers "on my traffic", not "on this one request" — and each ranking row expands into a per-request breakdown, worst first, because an average can hide a model that is fine on 18 of 20 requests and catastrophic on 2.

The builder's **Prompt variants** step holds the model constant and varies the request instead: name a variant and give it a system prompt, and every candidate answers every variant against the same rubric and judge, ranked one row per model × variant. A variant left without a system prompt replays the request exactly as served, so your current prompt sits in the comparison under its own name. Variants multiply the run count, and the run plan says so before you start.

You author a variant against the request, not from memory. **Request as served** lists every message of the source request, numbered; **Start from served prompt** drops the real system prompt into the variant so you edit it rather than retype it; and as you type, a diff under the box shows exactly what your version changes. **Message patches** work the same way: pick the message you want to replace from a list of the request's own messages, its text opens for editing, and the diff shows the transform — compress a tool result, hold everything else frozen, and the benchmark answers whether the reasoning survived. On a recording, the picker shows the first sampled request and the same position is patched in all of them, so an index that a shorter sampled request doesn't have is refused when you save, not minutes into the spend.

For recorded agent traffic, the judge framing **Next action** (in the evaluation builder) asks a sharper question than answer quality: at each captured decision point, the candidate proposes one next move against the same frozen history — every real tool result included, nothing simulated — and the judge states whether it beats what production actually did. The rankings then carry a **Vs production** column: "better-or-equal move in N% of decisions".

A recording-based benchmark also projects each candidate's cost onto the capture's real request rate: "as served, this traffic projects to $B/month; this candidate would be $X/month" — at API list prices, judge spend excluded. The projection only appears when the capture spans at least 10 minutes; a rate measured more briefly says more about when you clicked stop than about your traffic.

Evaluations are immutable — a changed rubric or candidate list is a new evaluation (use **Duplicate**), so past scores always mean what they meant. Failed runs can be retried without re-paying for answers already generated, and a running benchmark can be cancelled mid-flight.

When a verdict holds, **Route here** on a ranking row applies it: the routing step that served the benchmark's incumbent is updated to the winning candidate (provider, key and model change; temperature, token limits and reasoning effort stay as you set them — the benchmark didn't measure changing those). Every applied change is recorded against the benchmark batch that justified it and listed on the evaluation page, where one click reverts it. If routing has been edited since the benchmark ran and no step unambiguously serves the incumbent anymore, the apply refuses and tells you to edit the step directly rather than guessing.

A downgrade decision is only valid for the traffic it was measured on, so an applied change offers **Keep honest**: the same rubric and judge score a few live answers a day (judge cost only — the answers were already served), and when the rolling live average sits below the benchmark baseline for two sweeps in a row the evaluation raises a *below baseline* alert. The alert clears on its own when scores recover, and monitoring can be paused any time.

## Playground

**Playground** (in the sidebar, or the Playground button on a router's page) is a conversation thread you can point at any configured provider key × model, one turn at a time. Pick a key and a model, say something, and the answer streams back with what it cost, how long it took, its token counts, and a link to the request log. Switch the model between turns and the thread continues on the new one — each answer is labelled with the model that gave it — or press **Ask again** to send the last question to whatever model is now selected, which is the quickest way to put two models side by side on the same prompt.

Attach up to four images to a turn to try a model's image support. The picker shows what the [model catalog](/docs/models/) says the selected model can do — images, tools, reasoning, prompt caching, context window, list prices — and warns when you attach an image to a model the catalog says doesn't take them; it sends anyway, because the provider's own answer is the point. A model the catalog doesn't know can still be typed in by id.

Every turn is a real dispatch through the proxy pipeline, so what the model receives is exactly what a client sending that request would have had forwarded, and each turn is stored as a request log with its bodies, fidelity record and cost. Playground turns are filed under the router chosen at the top of the page (**Log under**) but tagged as playground traffic, so they never count toward that router's request, spend or latency figures. The thread itself lives in the page: reload and it starts empty, while its turns remain in the logs.

## Billing

Hosted service only. **Billing** (under your account menu, or `/billing`) shows your subscription status and carries two buttons: **Subscribe** opens Stripe Checkout for the $19/month plan, and **Manage subscription** opens the Stripe Billing Portal, where you change the card, download invoices, or cancel. Stripe is the source of truth — status changes (payment failure, cancellation) reach DodoRouter over webhooks within seconds.

While the account has no active subscription, the dashboard redirects to the billing page, proxy requests answer [`402`](/docs/api/#error-responses), and [agent-access](/docs/agent-access/) tools refuse to run; settings and log-out stay reachable. Self-hosted instances have billing disabled unless you set `STRIPE_SECRET_KEY` — see [Self-hosting](/docs/self-hosting/#environment-variables).
