---
title: Dashboard Guide
description: A tour of every page in the DodoRouter web dashboard.
section: Dashboard
order: 11
---

# Dashboard guide

Open your application to see **Overview**, **Conversations**, **Experiments**, **Routing** and **Costs**. **Connections** and **Settings** manage the account. Settings links to router keys and agent activity.

With one application, the signed-in home opens it directly. With several, choose one. Without an application, you can still work with individual routers. Expand **Workspace tools** for the account-wide dashboard, incidents, logs, router sessions, recordings, evaluations, pipeline studio, playground and router directory. Existing links continue to work.

## Applications

Open **Applications** in the header, choose **New application**, name your product and select its existing routers. For example, Walkbot can group conversation, writing and narration. This includes historical and future traffic on those routers. Endpoints, routing order, credentials, billing and agent permissions stay the same.

- **Overview** shows the last 24 hours of production requests and recent conversations. When recent writing requests are eligible, the comparison card identifies the observed writer, sample count and linked narration. A suggested alternative comes from the model catalog for the same connection. It has not been tested yet. Session counts use distinct session IDs. Requests without a session still contribute to costs and errors.
- **Conversations** groups related requests and events by exact session ID across the selected routers. Send a unique conversation ID on each participating route. Use parent or cause IDs for links and application events for playback evidence. Open a timeline, download its trace or compare the captured session.
- **Experiments** starts with Speed, Quality, Cost, Model or Custom. The first four set a goal for [Compare experiences](/docs/pipeline-experiments/). Custom opens manual selection. Expand **More ways to compare** for saved conversations, scoring rubrics, recordings and custom pipelines. Review the proposed inputs, connections and price before running. Experiments appear when their router and all recorded source routers belong to the application.
- **Routing** shows your [application URL](/docs/api/application-routes/) and route slugs. **Try it** opens Playground. **Review routing** shows the primary model and optional fallbacks. Any production change affects every caller of that router.
- **Costs** shows estimated production spend by router for 24 hours and how many requests have pricing. Playground activity and replays are excluded. Conversation totals cover the displayed session and can span a longer period.

Choose **Switch application** to open another product. The main dashboard and workspace navigation still cover the whole account. Use **Edit application** to change membership or remove the grouping. This preserves the routers, logs and experiments. A shared router contributes all of its traffic to every application that includes it, so adding application totals can double-count spend. Use separate routers for separate reporting.

### Live flow

Choose **Live flow** from Overview or Routing. To focus on one conversation, choose **View flow** from its row or **Follow** in the activity feed. The viewer is read-only and needs no pipeline definition.

Each lane shows a route and its latest observed model or application event. A pending request takes priority while it is active. Idle lanes show the configured models. Pulses represent grouped activity updates, so their speed and count do not measure latency or throughput. Some providers only emit a completed log. The viewer excludes Playground, replayed requests and cached idempotent responses.

The activity feed shows up to 32 entries. **Inspect** opens the underlying request. **Latest linked path** connects unique parent or cause references in the same session within this window. For example, send a distinct `X-Dodo-Span-ID` with the writing request and its value as `X-Dodo-Parent-Span-ID` on narration. Send [application events](/docs/api/events/) to report actual playback. A completed synthesis alone cannot establish what the listener heard.

**Pause** freezes the display while the application continues running. **Play recent activity** walks through the captured arrivals at one step per second. It makes no provider calls and does not reproduce the original timing. **Return to live** catches up. The graph shows routing metadata, session identifiers and event names. Avoid putting sensitive content in identifiers or event names.

### Saved collections

In **Conversations → Saved collections**, search across the application's routes and select 1–20 session IDs. Name the collection to reopen those conversations later. These are bookmarks. They do not copy content or extend retention. Opening a collection checks the current routes. Missing conversations are counted and have no links. Inspect or compare an individual conversation from the collection. Removing a collection preserves the underlying traffic. Recordings remain available for time-based capture.

## Dashboard

Timestamps use your browser’s local time. Hover for the full date and time zone. Before the page connects, times are marked UTC. Summary durations use milliseconds below one second and seconds for longer calls. Recording latency covers all measured non-realtime calls, including requests beyond the first 100.

Use **All routers** to compare your fleet and review [router health and incidents](/docs/router-health/). Choose a router and a time window of one hour, 24 hours, seven days or 30 days. The overview refreshes every five seconds.

**Request outcomes** shows how many client requests received a successful response, alongside the total for that window. **Served directly** means the first attempt succeeded. **Recovered by fallback** means a later attempt delivered the response. Both count toward the delivery rate. **Failed** means the request ended in an error. Select any outcome to see its requests. When the window has no requests, **View request history** opens the same router across all time.

**Latest requests** shows up to four completed requests in the selected window. Open a failed or recovered request to inspect its **Trace**, or choose **View all** for the full list. **Back** returns to the router and window you were investigating. Below the requests, you can compare spend, latency, token usage and caching, then inspect providers, models, sessions and the routing chain.

The end-user spending table shows requests, tokens and spend for the selected router and time range. Switch between metered cost and API list price, or look up a specific customer by their exact ID. Requests without an identifier appear under **Unattributed**. A user’s spend shows **Unknown** if any request in that group lacks a price on the selected basis. The request detail page also shows the recorded user ID. [Tag requests with an end user](/docs/api/#track-usage-by-application-user).

## Routers

Open a router to configure its **Primary model and fallbacks**, connect your app and inspect recent requests. **Router setup** shows the next action. It sends you to Provider connections when a key is missing, opens the routing-step editor, or points to the exact step that needs a key. **Continue setup** brings you back from Provider connections.

In **Connect your app**, choose the API and client, then copy the URL and example. Set `DODO_ROUTER_API_KEY` to an active key for this router. **Check your URL and key** verifies authentication with zero model tokens. [First-request walkthrough](/docs/quickstart/).

For a Gemini Live client, put the desired Google Live or OpenAI Realtime step first in **Primary model and fallbacks**. Reconnect without a checkpoint to [switch providers](/docs/api/gemini-live/#switch-to-openai-realtime).

For a live voice session, select **OpenAI Realtime** or **Gemini Live**. Both show your router’s WebSocket URL and examples for the terminal, Python and Node.js. Gemini Live also shows the router root when the example uses the Google Gen AI SDK. For a spoken reply saved as a WAV file, select **Chat audio clips**. [OpenAI Realtime](/docs/api/realtime/) · [Gemini Live](/docs/api/gemini-live/) · [Chat audio input and output](/docs/api/chat-completions/#audio-input-and-output).

Keep the page open to follow **Inspect failure** or **View trace** directly to your request. The final setup milestone requires a successful client request, including one served by a fallback. Playground turns, evaluations and dashboard replays are tracked separately.

[Review routing changes](/docs/routing-changes/) before choosing **Apply changes**. You can add, edit and reorder routing steps here, choose the key for each step, and configure context-overflow behavior. When you change a step's provider or plan, check the key shown for that selection. If you have no matching key, setup points you back to Provider connections.

### Enable narration

Add ElevenLabs under **Provider connections** and select it under **Edit Router → Speech synthesis**. Your app can now [stream speech](/docs/api/speech/) without adding a chat step. Choose **Off** to disable narration for this router.

## Providers

Open **Provider connections** to manage the credentials DodoRouter uses upstream. Add/rename/delete provider API keys, grouped by provider. Each key shows a live status badge — verified valid (green), invalid (red), out of quota (amber), or not-yet-verified (click to check) — so a routing step referencing a broken key is visibly flagged before you find out the hard way in production.

## API Keys

Open **Router keys** to manage the credentials your apps use to call DodoRouter. Each router card shows its endpoint URL and active API keys, with names, masked prefixes, and creation dates. Use **Create key** to add a key for another client without interrupting existing clients. Copy the secret immediately: it is shown only once. **Revoke** disables just the selected key after confirmation. To rotate safely, create a replacement, update the client, then revoke the old key. Activity counts apply to the whole router, across all its keys.

## Agent Activity

What coding agents connected over [MCP](/docs/agent-access/) have been doing with your traffic. There is nothing to create here — agents connect over OAuth and you approve them in the browser — so the page is the record: which agents are connected, how many calls each made, which of them actually read prompt and response text, and every individual call filterable by allowed / denied / errored. Refused calls are recorded too, which is what makes the page worth reading.

## Logs

Choose **Logs** for [search, trace comparison, shortcuts and Playground handoff](/docs/investigate/).

Request timestamps use your browser's local timezone in the router's recent
logs, the Requests list, dashboard recent requests, session and recording logs,
and replay comparisons. Hover over a timestamp for the full local date, time
and timezone. Live updates use the same timezone. Before JavaScript connects,
the fallback is explicitly labelled UTC; stored and API timestamps remain UTC.

Combine **Router**, **Time range**, **Status** and **Favorites only** to investigate live proxy traffic. The list shows up to 100 requests and the total number of completed requests matching your filters. When requests are still running, the header shows how many visible rows are in flight. With a router selected, **Failed or recovered** also shows which providers and models were involved. The URL preserves your filters so you can bookmark the view or return to it after inspecting a request. Use the star on a row to save it.

Failed and recovered requests open directly to their **Trace**. Requests served directly open to **Conversation**. Each detail page also includes raw request and response JSON, timing, cost, and a **Replay** action to compare another model’s result. When a provider stops mid-response and the next one continues the stream, the failed attempt is labeled **mid-stream handoff** and shows the partial text already sent to the client. In-flight rows show the backup step as it takes over.

For a voice turn, open **Conversation** to read any transcript the provider supplied. **You** identifies the user’s speech and **OpenAI** or **Gemini** identifies the reply. Either speaker can appear on its own. Older turns and turns without captured text show a message explaining that no transcript was captured. [OpenAI Realtime logs](/docs/api/realtime/#routing-and-logs) · [Gemini Live logs](/docs/api/gemini-live/#routing-and-logs).

The log page also shows a **Context breakdown**: input tokens bucketed by what the context was made of — system prompt, tool definitions, history, tool results (split per tool), pasted file contents — and how much of each sat in the cacheable prefix. "Tool results are 60% of this request's tokens, mostly one `Read`, and they sit after the cache breakpoint" is the sentence that tells you what to trim. Shares are allocated pro-rata against the billed total (no provider publishes its tokenizer), so trust the percentages and treat per-bucket absolutes as estimates. The same breakdown rides `get_log` and, summed per session, `get_session` on [agent access](/docs/agent-access/).

For a voice turn that used tools, open **Trace → You sent** for tool definitions and calling options. Expand **Recorded turn summary** for the calls and results. In a Gemini Live session, expand a tool event in **Conversation** or **Event timeline** to see its details.

To test one question, open the conversation timeline and expand **Replay one voice turn**. Preview the saved Gemini microphone clip and choose a replay destination. A Google connection offers Gemini thinking and setup controls. OpenAI API and OpenAI Codex connections offer a Realtime model and voice. The Codex plan label shows the equivalent API price when available. The destination receives the recording and reconstructed history. You can override instructions on either provider. Use recorded tools or disable them. Each run uses provider quota and may incur charges. Listen to the new reply and check its transcript, timing, cost and linked log. [Replay setup and live tools via MCP](/docs/conversation-replay/#replay-one-gemini-live-turn).

For a Gemini Live turn, open **Conversation → System prompt** to read the instruction text from the connection setup. In the session view, expand **System prompt** before the first turn or where the prompt changes. Older turns can lack setup information. [Gemini Live system prompt](/docs/api/gemini-live/#system-prompt).

For [xAI Responses](/docs/api/responses/#native-xai-search), open **Conversation** for the answer and linked sources. **Trace** shows declared tools, tool choice, calls, URL citations, fetch counts and saved stream events. The conversation timeline places tool calls at response completion when individual execution times are unknown.

## Sessions & Recordings

Use **Sessions** or **Recordings** to search across your routers by ID, name or router. The same session ID on two routers has separate histories.

Choose **Oldest first** to read from the beginning. The browser remembers your preference on subsequent visits. While you read further down, new completed exchanges wait behind a button. Select it to see the newest activity. **Session activity** charts the whole session chronologically. With more than 100 exchanges the chart groups consecutive requests into 100 columns. Each bar links to the exchange with the highest value for that metric in the group. Rows have independent scales. Expand **Response preview** for up to 500 characters of retained text, including Messages, Responses, Gemini and chat formats.

For an unnamed session, the detail page uses a short excerpt of the first request as its heading when available. This stays local to the page. Editing the session name overrides it. Input growth is flagged when a request adds at least 1,024 tokens and 50% compared with the preceding request. Cost flags compare individual requests with the median of at least five positive metered costs and appear at three times the median. Earlier flags update as new exchanges change the median. For recorded voice timelines, **Longest tool waits** pairs tool calls and results by ID on the current page. Times include transport and client work. Ordinary text requests do not record external tool execution time.

Median and p95 latency cover all measured non-realtime requests in the session across all pages. They interpolate between adjacent observations, as the router dashboard does. The dashboard covers a time window and can include a different set of requests. Delivery includes successful fallbacks.

### Follow a conversation across routers

Select **Conversations** in the sidebar or command palette. Send a unique `X-Session-Id` for each conversation and reuse it across routers, including your [application events](/docs/api/events/). Use the router's configured session header if you changed it. The exact ID groups requests within one account. Reusing an ID for unrelated jobs combines them. **By router** opens the original session directory. You can also open **Cross-router timeline** inside a router session.

Filter by **Interruptions**, **Failed requests**, **Playback** or **Multiple routers**. The directory counts application reports of interruptions, discards and cancellations. The timeline can also show provider interruptions. Playback counts reported starts. Missing playback reports leave the listener experience unknown. Activity bars group request completions and app events into 24 intervals per conversation, with failed requests in red. Each row scales independently. Span includes estimated request starts. Known cost excludes unpriced requests. Use **Hide previews** to omit prompt and transcript excerpts while keeping names and IDs.

Open a row from **Interruptions** to jump to the first interruption. **All**, **Highlights** and **Interruptions** in the player narrow the list of moments. Choose a moment to inspect its evidence and related events. Use the Conversations back link to restore your search and filter.

Open a conversation and press Play. The player shows which sides were recorded. **Model audio arrived** marks when the router received audio. It can appear even when the model recording was never saved. Follow captions during playback, choose **Transcript** to browse spoken exchanges, or choose **Next reply** to jump to the next model response and start playback.

For transcript-only replies, turn on **Read missing replies** before pressing Play or Next reply. The browser uses a local synthetic voice when available. Timing and delivery are approximate. Saved model clips take priority, including partial clips. Synthetic speech stays out of device reconstruction and exports. For the original voice in future sessions, [capture both sides](/docs/api/gemini-live/#save-audio-for-playback).

Scrub, zoom or mute individual tracks. Select an event to see its parent, cause and linked request when available. Click a gap or drag on the ruler to see the requests active in the interval. Costs count each overlapping request in full. **New activity** lets you refresh without moving the playhead during inspection.

When saved output matches reported playback segments, use **Device reconstruction** to listen to [reported playback segments](/docs/api/events/#listen-to-a-device-reconstruction). Source clips follow first-chunk arrival times with continuous audio inside a clip. Older clip positions are approximate. First device playback measures from the earliest visible event. Device clocks must be synchronized with the server for reliable comparisons.

The view includes up to 500 requests and 2,000 application events. Large, incomplete or truncated timelines can be missing detail. Application events and logs remain separate records. **Export trace** downloads JSON with event attributes and captured transcript text, without WAV files. Use **Fork here** on the timeline to preselect upcoming text requests or **Replay microphone with Gemini Live** for saved voice inputs. For live application searches across Gemini Live and GPT Realtime, use [continuous replay via MCP or Elixir](/docs/conversation-replay/#continuous-replay-with-live-tools). [Fork a conversation or compare interruption policies](/docs/conversation-replay/).

Open **Experiments** to [compare models](/docs/evaluations/) on individual requests or [compare experiences](/docs/pipeline-experiments/) across writing and narration. **Saved** includes timing changes for text runs and [external application comparisons](/docs/elixir-replay/). Choose **Batch replay** for paid comparisons or **Compare timelines** for [synchronized timelines](/docs/comparison/) from the [application replay SDK](/docs/application-replay/).

### Inspect a single router

Open a router and choose **Sessions** to compare conversations by request count, tokens, cost and last activity. The time span runs from the first to the last logged request, including pauses. Each row shows the session ID first, followed by the user ID when supplied and the latest model. IDs longer than 16 characters show their first and last six characters. Hover over either ID to see it in full. **Audio** means the session has a saved clip. Error counts and cache warnings point to conversations worth inspecting.

A session name takes priority. Otherwise the list looks for a short excerpt in the first three requests and the latest request, preferring a longer question over a brief greeting. For voice sessions it uses the input transcript or a speaker-labelled reply. Previews are generated locally and never sent to a model. **Hide previews** omits conversation text from the list while you page through it. Session names and identifiers remain visible.

Open a session to see the newest exchanges first. New exchanges appear at the top of the first page. Events within each exchange stay in chronological order. Send the same `X-Session-Id` on each related request. An optional `X-Session-Name` gives it a readable label. A router can use a custom header for the session ID. [Session configuration](/docs/concepts/#sessions).

Gemini Live turns, including those bridged to OpenAI Realtime, appear in Logs while they are in flight. With a session ID, an active turn also appears under **Sessions**, even before the first turn finishes. A turn that disconnects before completion disappears from the in-flight display.

Open a Gemini Live or GPT Realtime session in **Conversation** to read saved transcripts, including earlier sessions. The speaker label identifies Gemini or OpenAI. On Gemini Live connections, expand **System prompt** for the accepted setup instructions or **Text forwarded to Gemini** or **Text forwarded to OpenAI** to read context your client supplied. When the router observed the first reply audio, the context row shows how far before or after it the text was forwarded.

A reply stays in one speaker row when the first audio arrives between transcript fragments. Choose **Event timeline** to see the audio marker in order with the fragments, local timestamps and elapsed milliseconds. **Transcript received** marks when the router received transcribed words. Older turns show the transcript and completion time if available. **View log** opens the underlying request and its trace. You can also reach the session from a turn’s **View session conversation** link. [Gemini Live timeline](/docs/api/gemini-live/#session-timeline).

**Session details** shows reported token usage, estimated cost and successful requests. On smaller screens, expand it above the conversation. In a voice-only session, **Jump to turn** takes you directly to a numbered exchange and marks interruptions. An interrupted reply can still be a successful request.

Use **Recordings** to capture traffic over a chosen interval. Start a recording, run the workload, then stop it. Open the recording to inspect its requests or choose **Benchmark this recording** to compare how other models handle the same workload. [Recordings API](/docs/api/recordings/).

If a session's cache use changes, open the first diverging request and check **Cache evidence**. It can identify a changed tool, system prompt, or conversation message from signatures computed before storage truncation. The comparison uses the latest earlier-starting successful request recorded for the same router and session. Changes in model, key, provider or endpoint can make a baseline incompatible. [Diagnose a change in cache use](/docs/troubleshooting/#why-did-my-prompt-cache-stop-hitting).

## Pipeline experiments

Open **Experiments** to [compare pipelines](/docs/pipeline-experiments/). Use one prompt across several writers and voice configurations, listen to the blind samples, then reveal their identities and compare time to the first sentence and playable audio, queue waits, estimated playback gaps and cost. Rerunning a saved definition creates a separate experiment.

Choose **[Compare experiences](https://api.dodorouter.com/experiments/pipelines/from-traffic)** to try a new writer on real stories. Start with a discovered flow, review the proposed examples and price, then listen blind. If recorded speech has no direct link, select a voice explicitly for narration or compare writing alone. Experience the measured delay before each audio sample or skip the wait. Vote for a take or mark a tie, reveal the results and review a proposed routing change before applying it.

## Evaluations

Choose a request or recording to start. Compare scored runs, the score range and average billed generation cost with the list-price estimate. The comparison excludes judge charges. A low score spread on a small sample offers little evidence about new workloads. Use the cost axis for price comparisons and the speed axis for latency.

Open a request's **Evaluations** menu or a recording's **Benchmark this recording** action. The builder lets you choose candidates, a judge, success criteria and repetitions. The results show quality, consistency, latency and generation cost, with the individual answers available for inspection. [Compare models on real requests](/docs/evaluations/).

## Playground

**Playground** (under Workspace tools or **Try it** in Routing) is a conversation thread you can point at any configured provider key × model, one turn at a time. Pick a key and a model, say something, and the answer streams back with what it cost, how long it took, its token counts, and a link to the request log. Switch the model between turns and the thread continues on the new one — each answer is labelled with the model that gave it — or press **Ask again** to send the last question to whatever model is now selected, which is the quickest way to put two models side by side on the same prompt.

Attach up to four images to a turn to try a model's image support. The picker shows what the [model catalog](/docs/models/) says the selected model can do — images, tools, reasoning, prompt caching, context window, list prices — and warns when you attach an image to a model the catalog says doesn't take them; it sends anyway, because the provider's own answer is the point. A model the catalog doesn't know can still be typed in by id.

### Try a live voice model

Choose a **Google Gemini** key with `gemini-4-live` or `gemini-3.8-live` or an **OpenAI** key or eligible **OpenAI Codex** connection with `gpt-realtime-2.1`. Choose **Start conversation**, allow microphone access, and speak. Your browser plays the reply as it arrives. You can interrupt by speaking again. Choose **End conversation** to release the microphone. Microphone access requires HTTPS or localhost. [Gemini Live setup](/docs/api/gemini-live/) · [OpenAI Realtime setup](/docs/api/realtime/).

The session uses the key and model in the picker. The **System prompt** applies when you start a conversation. Changing the model, key or logging router ends the active connection. **Recent voice turns** links to the request log and shows token counts and estimated cost when available. Open a turn to read any transcript the provider supplied. Audio is not saved by default.

For **Gemini Live**, choose **Save audio for this conversation** before starting. Select **Microphone only**, **Gemini only** or **Both** with participants’ permission. The setting returns to **Off** when the conversation ends. Listen from the turn log or the session’s **Conversation** view. The router owner can also [grant agents access to saved clips](/docs/agent-access/#give-an-agent-access-to-gemini-live-recordings). Deleting the log deletes its audio. [Capture limits and formats](/docs/api/gemini-live/#save-audio-for-playback).

### Send an audio clip

For an OpenAI Chat Completions audio model such as `gpt-audio-1.5`, attach one WAV or MP3 of up to 5 MB in the composer. Add a question if you like. Select **Spoken reply** to listen to the answer in the thread. You can also type a question and request a spoken reply without attaching audio. The thread holds up to 12 MB of audio. Use **Clear** to start a fresh thread when you reach that limit or want to switch an audio conversation to a text-only model. [Chat Completions audio](/docs/api/chat-completions/#audio-input-and-output).

Playground turns use the selected provider key and can incur provider charges. **Log under** chooses the router that owns these logs. Playground traffic is excluded from the router’s production request, spend and latency figures. Reloading the page starts a fresh thread.

## Billing

Hosted DodoRouter costs **$99 USD per developer per month**. Each developer subscribes through their own account. Model providers bill usage separately.

Open **Billing** from your account menu or visit `/billing`. Choose **Subscribe** to open Stripe Checkout. If you already subscribe, choose **Manage subscription** to see your current rate, update your card, download invoices, or cancel. Stripe sends subscription changes to DodoRouter by webhook.

While the account has no active subscription, the dashboard redirects to the billing page, proxy requests answer [`402`](/docs/api/#error-responses), and [agent-access](/docs/agent-access/) tools refuse to run; settings and log-out stay reachable. Self-hosted instances have billing disabled unless you set `STRIPE_SECRET_KEY` — see [Self-hosting](/docs/self-hosting/#environment-variables).
