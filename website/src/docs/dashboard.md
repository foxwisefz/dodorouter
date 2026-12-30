---
title: Dashboard Guide
description: A tour of every page in the DodoRouter web dashboard.
section: Dashboard
order: 11
---

# Dashboard guide

Select a route and choose **Edit → GPT-Live tool backend** to enable [GPT-Live function calls](/docs/api/gemini-live/#switch-to-gpt-live-1-2). Leaving it blank disables function calls for GPT-Live. Delegation uses the route’s OpenAI connection and incurs separate charges.

Open an application to see **Overview**, **Conversations**, **Experiments**, **Routing** and **Costs**. **Providers** manages connections shared across your applications. **Settings** contains account details, keys and connected agents.

Your first signed-in visit creates **My application** if you have no applications yet. Choose **Edit application** to rename it, then **Set up a route**. With multiple applications, choose one on the home screen.

## Applications

**Applications** puts active products first. **Connected** counts distinct production voice session IDs with an open Gemini Live or OpenAI Realtime connection on this server. A call stays visible during silence. **In flight** counts requests currently being processed, including tracked voice turns. A single call can appear in both counts. Shared routes appear under each product, and the top totals count them once. Playground and replay traffic are excluded.

Each bar shows completed requests for one minute, oldest on the left. Red marks a minute with failures. Hover for counts. Use **Live flow** to follow work across routes, or select a connected session from Applications, Overview or Conversations. Its timeline opens immediately and displays the first saved turn or event automatically. Use **New activity** to refresh subsequent turns without interrupting your review.

On a GPT-Live timeline, **Estimated session cost** combines connected time, delegated model tokens and other priced requests. **Provisional** means a connection still lacks a confirmed final duration. **Partial estimate** leaves out unavailable charges. Older sessions use today’s catalog for missing estimates without changing the original logs. These figures estimate usage and may differ from the provider invoice.

One application represents one product. A voice assistant might have Conversation, Story writing and Narration routes. Use **Switch application → New application** to create another product. Existing routes can be shared.

- **Overview** shows completed production requests over the last 24 hours alongside the previous day's volume. Each bar opens one hour of requests. Direct successes and requests recovered by fallback both count as successes. Choose **Investigate** to [follow an incident into a conversation](/docs/investigate/#start-with-an-incident). Recent conversations and an optional writing comparison appear below production health.
- **Conversations** groups related requests and events by exact session ID across the selected routers. Send a unique conversation ID on each participating route. Use parent or cause IDs for links and application events for playback evidence. Open a timeline, download its trace or compare the captured session.
- **Experiments** brings together saved comparisons, scored evaluations and conversation experiments from the application’s routes. Historical results stay at their original URLs. Choose **New experiment** to start a blind review. Open **Change review method** for automated scoring or a replay of selected requests. Saved results share navigation back to Experiments and links to the decision and evidence when available.
- **Routing → Sessions** opens live and saved conversations for one route. You can also choose **Sessions** in the route header. **Connected now** shows active voice connections on that route. Saved conversations include related requests, events and costs from other routes in the same application. Select **All routes** to remove the route filter.
- **Routing** includes [Change history](/docs/routing-changes/) for comparing production traffic and reviewing rollbacks. It shows your [application URL](/docs/api/application-routes/) and named routes. Choose **Add route** to add one, **Try it** to test a model, or **Review routing** to configure the primary model and optional fallbacks.
- **Costs** shows estimated production spend by router for 24 hours and how many requests have pricing. Playground activity and replays are excluded. Conversation totals cover the displayed session and can span a longer period.

Choose **Edit application** to change membership. Each shared route contributes all its traffic to each application that includes it. Summing those totals can double-count spend. Adding a route grants access to keys authorized for all routes. Removing it ends access through this application. Deleting the application removes its keys and saved collections. Its routes, existing route keys, logs and experiments remain.

### Investigate memory

Open **Overview** or **Conversations** and follow a memory badge to inspect a reconnect. **Live flow** also links its latest observed memory activity. The [continuity event contract](/docs/api/context-continuity/) explains how to report context changes without sending transcript content.

Review the device signal, provider restoration and transcript policy side by side. Select the evidence links to inspect their timeline events. Later passage counts appear separately from reconnect-time indexing. A risk is a reason to investigate, not proof that a wrong answer resulted.

For a semantic check, choose **Set up paid review**. If a conversation has no memory observations, choose **Investigate memory** below the timeline. Enter authorized excerpts or select transcript fragments in the timeline and add them to the open form. Check the earlier evidence, later question, actual answer and assessment criteria. Select a provider connection and priced text model. Set the USD limit and choose **Preview cost**.

Only **Confirm paid review** sends the four fields and reviewer instructions to the chosen provider. Each preview permits one dispatch for ten minutes. The budget gates an estimate at list rates with a requested 512-token response limit. It cannot cap a provider invoice. Results use reported token counts when available and label estimated costs otherwise. Failed calls may incur charges.

The latest 20 reviews show relevance verdicts, cited fields, suspected issues and your assessment. Include explicit evidence of tool activity in the history field if you want the judge to assess a missed recall, a poor query or ignored evidence. It can also flag unsupported memories or stale facts. Choose **Agree**, **Disagree** or **Unsure**. The review record omits the supplied excerpts, but the saved explanation may contain sensitive details. Restrict access accordingly. A pending review after a disconnect may already have incurred charges. Check provider usage before starting another review.

## Live flow

Choose **Live flow** from Overview or Routing. To focus on one conversation, choose **View flow** from its row or **Follow** in the activity feed. The viewer is read-only and needs no pipeline definition.

Each lane shows a route and its latest observed model or application event. A pending request takes priority while it is active. Idle lanes show the configured models. Pulses represent grouped activity updates, so their speed and count do not measure latency or throughput. Some providers only emit a completed log. The viewer excludes Playground, replayed requests and cached idempotent responses.

The activity feed shows up to 32 entries. **Inspect** opens the underlying request. **Latest linked path** connects unique parent or cause references in the same session within this window. For example, send a distinct `X-Dodo-Span-ID` with the writing request and its value as `X-Dodo-Parent-Span-ID` on narration. Send [application events](/docs/api/events/) to report actual playback. A completed synthesis alone cannot establish what the listener heard.

**Pause** freezes the display while the application continues running. **Play recent activity** walks through the captured arrivals at one step per second. It makes no provider calls and does not reproduce the original timing. **Return to live** catches up. The graph shows routing metadata, session identifiers and event names. Avoid putting sensitive content in identifiers or event names.

### Saved collections

In **Conversations → Saved collections**, search across the application's routes and select 1–20 session IDs. Name the collection to reopen those conversations later. These are bookmarks. They do not copy content or extend retention. Opening a collection checks the current routes. Missing conversations are counted and have no links. Inspect or compare an individual conversation from the collection. Removing a collection preserves the underlying traffic. Recordings remain available for time-based capture.

<a id="dashboard"></a>

## Route performance

Timestamps use your browser’s local time. Hover for the full date and time zone. Before the page connects, times are marked UTC. Summary durations use milliseconds below one second and seconds for longer calls. Recording latency covers all measured non-realtime calls, including requests beyond the first 100.

From **Overview → Route health** or **Costs → Route performance**, choose **All routes** to compare [health and incidents](/docs/router-health/) within this application. Select one route to inspect spend, failures, latency and cache use over one hour, 24 hours, seven days or 30 days.

**Request outcomes** shows how many client requests received a successful response, alongside the total for that window. **Served directly** means the first attempt succeeded. **Recovered by fallback** means a later attempt delivered the response. Both count toward the delivery rate. **Failed** means the request ended in an error. Select any outcome to see its requests. When the window has no requests, **View request history** opens the same router across all time.

**Latest requests** shows up to four completed requests in the selected window. Open a failed or recovered request to inspect its **Trace**, or choose **View all** for the full list. **Back** returns to the router and window you were investigating. Below the requests, you can compare spend, latency, token usage and caching, then inspect providers, models, sessions and the routing chain.

The end-user spending table shows requests, tokens and spend for the selected router and time range. Switch between metered cost and API list price, or look up a specific customer by their exact ID. Requests without an identifier appear under **Unattributed**. A user’s spend shows **Unknown** if any request in that group lacks a price on the selected basis. The request detail page also shows the recorded user ID. [Tag requests with an end user](/docs/api/#track-usage-by-application-user).

<a id="routers"></a>

## Routing

Open a route to configure its **Primary model and fallbacks**, connect your app and inspect recent requests. **Route setup** shows the next action. It sends you to Provider connections when a key is missing, opens the routing-step editor, or points to the exact step that needs a key. **Continue setup** brings you back from Provider connections.

In **Connect your app**, choose the API and client, then copy the URL and example. Set `DODO_ROUTER_API_KEY` to an active key for this router. **Check your URL and key** verifies authentication with zero model tokens. [First-request walkthrough](/docs/quickstart/).

For a Live voice client, put the desired Google Live, GPT-Live or OpenAI Realtime step first in **Primary model and fallbacks**. Reconnect without a checkpoint to [switch providers](/docs/api/gemini-live/#switch-to-openai-realtime).

For a live voice session, select **OpenAI Realtime** or **Live voice**. Both show your router’s WebSocket URL and examples for the terminal, Python and Node.js. Live voice uses `/v1/live` for Google and OpenAI. Change the routing step and reconnect to switch providers. For a spoken reply saved as a WAV file, select **Chat audio clips**. [OpenAI Realtime](/docs/api/realtime/) · [Gemini Live](/docs/api/gemini-live/) · [Chat audio input and output](/docs/api/chat-completions/#audio-input-and-output).

Keep the page open to follow **Inspect failure** or **View trace** directly to your request. The final setup milestone requires a successful client request, including one served by a fallback. Playground turns, evaluations and dashboard replays are tracked separately.

[Review routing changes](/docs/routing-changes/) before choosing **Apply changes**. You can add, edit and reorder routing steps here, choose the key for each step, and configure context-overflow behavior. When you change a step's provider or plan, check the key shown for that selection. If you have no matching key, setup points you back to Provider connections.

### Enable narration

Add ElevenLabs under **Provider connections** and select it under **Edit Router → Speech synthesis**. Your app can now [stream speech](/docs/api/speech/) without adding a chat step. Choose **Off** to disable narration for this router.

## Providers

Choose **Providers** in the sidebar or **Routing → Provider connections** in any application to manage the credentials DodoRouter uses upstream. Both links open the same account-wide list without the extra sign-in required for account settings. Add/rename/delete provider API keys, grouped by provider. Each key shows a live status badge — verified valid (green), invalid (red), out of quota (amber), or not-yet-verified (click to check) — so a routing step referencing a broken key is visibly flagged before you find out the hard way in production.

## API Keys

Choose **Routing → Application keys** or open the application’s keys in **Settings**. Name the key and select specific routes or **All current and future routes**. Copy the secret once and store it securely. To rotate, create a replacement, update the client, then revoke the old key. **Settings → Legacy route keys** manages older credentials. [See request examples](/docs/api/application-routes/).

<a id="agent-activity"></a>

## Connected agents

Open **Settings → Connected agents** to review MCP connections, calls, requested content and denied actions. [Connect an agent using OAuth](/docs/agent-access/).

<a id="logs"></a>

## Search requests

Choose **Conversations → Search requests** for [search, trace comparison, shortcuts and Playground handoff](/docs/investigate/).

Request timestamps use your browser's local timezone in the router's recent
requests, application conversations, capture search results,
and replay comparisons. Hover over a timestamp for the full local date, time
and timezone. Live updates use the same timezone. Before JavaScript connects,
the fallback is explicitly labelled UTC; stored and API timestamps remain UTC.

Combine **Route**, **Time range**, **Status** and **Favorites only** to investigate live proxy traffic. The list shows up to 100 requests and the total number of completed requests matching your filters. When requests are still running, the header shows how many visible rows are in flight. With a router selected, **Failed or recovered** also shows which providers and models were involved. The URL preserves your filters so you can bookmark the view or return to it after inspecting a request. Use the star on a row to save it.

Failed and recovered requests open directly to their **Trace**. Requests served directly open to **Conversation**. Each detail page also includes raw request and response JSON, timing, cost, and a **Try a change** action to compare another model’s result. When a provider stops mid-response and the next one continues the stream, the failed attempt is labeled **mid-stream handoff** and shows the partial text already sent to the client. In-flight rows show the backup step as it takes over.

If a Live call closes unexpectedly, open **Request Details**. The voice panel shows where each attempt failed. Look for **Parameter** to identify the field the provider rejected. **Code**, **Type** and **Status** show separate provider fields. A missing code appears as **Not supplied** and an unrecognized code as **Withheld**. Older records may combine code, type and status into one ambiguous value. **OpenAI credit balance exhausted** identifies a billing rejection on that attempt. Wait for the API organization’s balance to update before retrying. **Usage finalized** means the provider reported the final usage even if the conversation failed. Check playback before retrying. [Diagnose a 1011 close](/docs/troubleshooting/#live-voice-closes-with-1011).

On a reconnected call, **Conversation** shows whether the provider resumed its session or Dodo sent transcript history to a new one. [Enable voice recovery](/docs/api/gemini-live/#keep-context-after-reconnecting).

For a voice turn, open **Conversation** to read any transcript the provider supplied. **You** identifies the user’s speech and **OpenAI** or **Gemini** identifies the reply. Either speaker can appear on its own. Older turns and turns without captured text show a message explaining that no transcript was captured. [OpenAI Realtime logs](/docs/api/realtime/#routing-and-logs) · [Gemini Live logs](/docs/api/gemini-live/#routing-and-logs).

The log page also shows a **Context breakdown**: input tokens bucketed by what the context was made of — system prompt, tool definitions, history, tool results (split per tool), pasted file contents — and how much of each sat in the cacheable prefix. "Tool results are 60% of this request's tokens, mostly one `Read`, and they sit after the cache breakpoint" is the sentence that tells you what to trim. Shares are allocated pro-rata against the billed total (no provider publishes its tokenizer), so trust the percentages and treat per-bucket absolutes as estimates. The same breakdown rides `get_log` and, summed per session, `get_session` on [agent access](/docs/agent-access/).

For a voice turn that used tools, open **Trace → You sent** for tool definitions and calling options. Expand **Recorded turn summary** for the calls and results. In a Gemini Live session, expand a tool event in **Conversation** or **Event timeline** to see its details.

To test one question, open the conversation timeline and expand **Replay one voice turn**. Preview the saved Gemini microphone clip and choose a replay destination. A Google connection offers Gemini thinking and setup controls. OpenAI API and OpenAI Codex connections offer a Realtime model and voice. The Codex plan label shows the equivalent API price when available. The destination receives the recording and reconstructed history. You can override instructions on either provider. Use recorded tools or disable them. Each run uses provider quota and may incur charges. Listen to the new reply and check its transcript, timing, cost and linked log. [Replay setup and live tools via MCP](/docs/conversation-replay/#replay-one-gemini-live-turn).

For a Gemini Live turn, open **Conversation → System prompt** to read the instruction text from the connection setup. Older turns can lack setup information. [Gemini Live system prompt](/docs/api/gemini-live/#system-prompt).

For [xAI Responses](/docs/api/responses/#native-xai-search), open **Conversation** for the answer and linked sources. **Trace** shows declared tools, tool choice, calls, URL citations, fetch counts and saved stream events. The conversation timeline places tool calls at response completion when individual execution times are unknown.

## Sessions & Recordings

**Conversations** combines related activity across the application’s routes by session ID. **Saved collections** holds bookmarked conversations and **Request captures**, where you can find recording windows or start and stop a capture on a selected route.

Open a conversation to inspect its cross-route timeline. Old route-specific session links open this timeline. If the route belongs to several applications, choose the application first. For the original per-route request totals and token attribution, use [MCP](/docs/agent-access/) with `get_session`.

### Try a change

Open a conversation and choose **Try a change**. Text requests can be compared with different models or prompts. For saved voice turns, choose a question or replay a microphone recording when available. Inspect the selected inputs and provider charges before starting. From an individual request, **Try a change** opens the single-request comparison. The original live route stays unchanged.

### Follow a conversation across routers

Select **Conversations** in the sidebar or command palette. Send a unique `X-Session-Id` for each conversation and reuse it across routers, including your [application events](/docs/api/events/). Use the router's configured session header if you changed it. The exact ID groups requests within one account. Reusing an ID for unrelated jobs combines them. **By router** opens the original session directory. You can also open **Cross-router timeline** inside a router session.

Filter by **Interruptions**, **Errors**, **Playback** or **Multiple routes**. The directory counts application reports of interruptions, discards and cancellations. The timeline can also show provider interruptions. Playback counts reported starts. Missing playback reports leave the listener experience unknown. Activity bars group request completions and app events into 24 intervals per conversation, with failed requests in red. Each row scales independently. Span includes estimated request starts. Known cost excludes unpriced requests. Use **Hide previews** to omit prompt and transcript excerpts while keeping names and IDs.

Open a row from **Interruptions** to jump to the first interruption. **All**, **Highlights** and **Interruptions** in the player narrow the list of moments. Choose a moment to inspect its evidence and related events. Use the Conversations back link to restore your search and filter.

Open a conversation and press Play. The player shows which sides were recorded. **Model audio arrived** marks when the router received audio. It can appear even when the model recording was never saved. Follow captions during playback, choose **Transcript** to browse spoken exchanges, or choose **Next reply** to jump to the next model response and start playback.

For transcript-only replies, turn on **Read missing replies** before pressing Play or Next reply. The browser uses a local synthetic voice when available. Timing and delivery are approximate. Saved model clips take priority, including partial clips. Synthetic speech stays out of device reconstruction and exports. For the original voice in future sessions, [capture both sides](/docs/api/gemini-live/#save-audio-for-playback).

Scrub, zoom or mute individual tracks. Select an event to see its parent, cause and linked request when available. Click a gap or drag on the ruler to see the requests active in the interval. Costs count each overlapping request in full. **New activity** lets you refresh without moving the playhead during inspection.

When saved output matches reported playback segments, use **Device reconstruction** to listen to [reported playback segments](/docs/api/events/#listen-to-a-device-reconstruction). Source clips follow first-chunk arrival times with continuous audio inside a clip. Older clip positions are approximate. First device playback measures from the earliest visible event. Device clocks must be synchronized with the server for reliable comparisons.

The view includes up to 500 requests and 2,000 application events. Large, incomplete or truncated timelines can be missing detail. Application events and logs remain separate records. **Export trace** downloads JSON with event attributes and captured transcript text, without WAV files. Use **Fork here** on the timeline to preselect upcoming text requests or **Replay microphone with Gemini Live** for saved voice inputs. For live application searches across Gemini Live and GPT Realtime, use [continuous replay via MCP or Elixir](/docs/conversation-replay/#continuous-replay-with-live-tools). [Fork a conversation or compare interruption policies](/docs/conversation-replay/).

Open a timeline and choose **Compare conversations** to [line up two conversations](/docs/comparison/) from the same application. Compare external simulations using **Compare files or try an example**. Choose **Experiments → New experiment → Change review method → Replay selected requests** to test a new model on up to ten requests.

<a id="inspect-a-single-router"></a>

### Capture a workload

Open **Conversations → Saved collections → Request captures**. Choose a route, optionally name the capture and select **Start capture**. Run the workload, then choose **Stop capture**. Select the capture to open request search filtered to its ID. Old recording links lead to the same filtered view. Choose **Score responses** on a stopped capture or from its request list.

The [Recordings API](/docs/api/recordings/) still controls capture windows. Agents can call `get_recording` for totals and `list_logs` with `recording_id` to inspect the captured requests.

If a session's cache use changes, open the first diverging request and check **Cache evidence**. It can identify a changed tool, system prompt, or conversation message from signatures computed before storage truncation. The comparison uses the latest earlier-starting successful request recorded for the same router and session. Changes in model, key, provider or endpoint can make a baseline incompatible. [Diagnose a change in cache use](/docs/troubleshooting/#why-did-my-prompt-cache-stop-hitting).

## Comparing experiences

### Where to focus

Open an application’s **Overview → Where to focus**. Dodo checks production traffic on page load and when you select **Refresh**. A shared route includes requests from every application using it. No provider calls or routing changes happen during discovery.

- **Observed in production** compares the last 24 hours with the preceding 24. Choose **Inspect requests** for the route and time window. Failures and fallbacks open filtered requests. **See a test idea** links a cost or wait increase to a relevant comparison when one is available. If the route changed in the last day, **Check recent routing change** opens its [impact report](/docs/routing-changes/). Compare similar traffic before attributing a cause.
- **Test idea** proposes an alternative on a connection used by captured traffic. A related shift on that route can move the idea up the list. Check the examples before assuming they represent the issue. Preview the comparison, review the estimate, then decide whether to run it. Compare outputs blind before revealing identities.
- **Copy task for agent** prepares a read-only investigation or comparison estimate. Paste it into a connected [MCP client](/docs/agent-access/). Open **What will my agent do?** to inspect the task. Agents can start directly with `list_routers` and `list_opportunities`.

Dodo shows up to five shifts, prioritizing failures, fallback use, time to first byte and mean list cost in that order. Each 24-hour period needs at least 20 production requests on the route. Failure or fallback share must rise by at least five percentage points with at least five recent events. Median first byte or mean list cost must increase at least 30% and by at least 200 ms or $0.001 respectively. Both periods need 20 measurements and 80% coverage of served responses for timing or of requests for pricing. Sparse data can leave the list empty.

**Experiments → Worth testing** suggests specific changes on routes with replayable traffic. Choose a suggestion to open the observed configuration, or start with a goal and select a route. These are hypotheses drawn from model availability, supported settings and token rates. Only running a comparison measures the effect on your examples.

From **Overview → Investigate**, choose **Try a change** on a linked request to open the conversation’s replay options. Choose a voice trial there or compare the writing and speech requests from that conversation. A failed request alone may have no replayable writing example.

**Ready for blind review** surfaces up to three recent unfinished reviews, even when newer experiments have pushed them off the first history page. A scenario is eligible when every sample has completed with audio or text. History includes running experiments, drafts, finished reviews, scored comparisons and replays. Reopen a comparison to continue voting or reveal the results.

Use [MCP to create a custom comparison](/docs/pipeline-experiments/#three-writers-two-casts-six-samples) with several writers and voice configurations. Open the review link to listen blind, reveal the results and inspect timing, queue waits and cost. Repeating a saved run creates a separate experiment.

Choose **[New experiment](https://api.dodorouter.com/experiments/pipelines/from-traffic)** to try a new writer on real stories. Start with a discovered flow, review the proposed examples and price, then listen blind. If recorded speech has no direct link, select a voice explicitly for narration or compare writing alone. Experience the measured delay before each audio sample or skip the wait. Vote for a take or mark a tie, reveal the results and review a proposed routing change before applying it.

### Reading a result

Use **Decision** to return to the result summary and **Evidence** to inspect individual responses or runs. A replay reports its measured timing change. Blind comparisons from traffic use paired preferences. Custom experiments show personal ratings out of five after reveal. Automated reviews use judge averages out of 100 for the selected batch. Incomplete scores and ties are called out separately. A high score alone does not establish that a candidate will improve production.

### Automated review

Choose a request or recording to start. Compare scored runs, the score range and average billed generation cost with the list-price estimate. The comparison excludes judge charges. A low score spread on a small sample offers little evidence about new workloads. Use the cost axis for price comparisons and the speed axis for latency.

Open a request's **Experiments** menu or a capture’s **Score responses** action. The builder lets you choose candidates, a judge, success criteria and repetitions. The results show quality, consistency, latency and generation cost, with the individual answers available for inspection. [Compare models on real requests](/docs/evaluations/).

<a id="playground"></a>

## Try a model

Open **Routing → Try it** for a conversation thread you can point at any configured provider key × model, one turn at a time. Pick a key and a model, say something, and the answer streams back with what it cost, how long it took, its token counts, and a link to the request log. Switch the model between turns and the thread continues on the new one — each answer is labelled with the model that gave it — or press **Ask again** to send the last question to whatever model is now selected, which is the quickest way to put two models side by side on the same prompt.

Attach up to four images to a turn to try a model's image support. The picker shows what the [model catalog](/docs/models/) says the selected model can do — images, tools, reasoning, prompt caching, context window, list prices — and warns when you attach an image to a model the catalog says doesn't take them; it sends anyway, because the provider's own answer is the point. A model the catalog doesn't know can still be typed in by id.

## Replay the whole conversation

Open a conversation with saved microphone audio and expand **Replay the whole conversation**. Choose a matching connection and model and select **Run paid session replay**. The provider receives microphone clips and initial instructions. Tools are disabled. Inspect the new timeline for audio and timing. For experimental tools or simulated listener behavior use [continuous MCP replay](/docs/conversation-replay/#continuous-replay-with-live-tools).

### Try a live voice model

Choose a **Google Gemini** key with `gemini-live-1`, `gemini-live-duplex-1` or `gemini-4-live`, an **OpenAI** key with `gpt-live-1.2`, or an **OpenAI** key or eligible **OpenAI Codex** connection with `gpt-realtime-2.1`. Duplex and GPT-Live charge for connected time, including silence. Choose **Start conversation**, allow microphone access, and speak. Your browser plays the reply as it arrives. You can interrupt by speaking again. Choose **End conversation** to release the microphone. Microphone access requires HTTPS or localhost. [Gemini Live setup](/docs/api/gemini-live/) · [OpenAI Realtime setup](/docs/api/realtime/).

The session uses the key and model in the picker. The **System prompt** applies when you start a conversation. Changing the model, key or logging router ends the active connection. **Recent voice turns** links to the request log and shows token counts and estimated cost when available. Open a turn to read any transcript the provider supplied. Audio is not saved by default.

For **Gemini Live**, choose **Save audio for this conversation** before starting. Select **Microphone only**, **Gemini only** or **Both** with participants’ permission. The setting returns to **Off** when the conversation ends. Listen from the turn log or the session’s **Conversation** view. The router owner can also [grant agents access to saved clips](/docs/agent-access/#give-an-agent-access-to-gemini-live-recordings). Deleting the log deletes its audio. [Capture limits and formats](/docs/api/gemini-live/#save-audio-for-playback).

### Send an audio clip

For an OpenAI Chat Completions audio model such as `gpt-audio-1.5`, attach one WAV or MP3 of up to 5 MB in the composer. Add a question if you like. Select **Spoken reply** to listen to the answer in the thread. You can also type a question and request a spoken reply without attaching audio. The thread holds up to 12 MB of audio. Use **Clear** to start a fresh thread when you reach that limit or want to switch an audio conversation to a text-only model. [Chat Completions audio](/docs/api/chat-completions/#audio-input-and-output).

Playground turns use the selected provider key and can incur provider charges. **Log under** chooses the router that owns these logs. Playground traffic is excluded from the router’s production request, spend and latency figures. Reloading the page starts a fresh thread.

## Billing

Hosted DodoRouter costs **$99 USD per developer per month**. Each developer subscribes through their own account. Model providers bill usage separately.

Open **Billing** from your account menu or visit `/billing`. Choose **Subscribe** to open Stripe Checkout. If you already subscribe, choose **Manage subscription** to see your current rate, update your card, download invoices, or cancel. Stripe sends subscription changes to DodoRouter by webhook.

While the account has no active subscription, the dashboard redirects to the billing page, proxy requests answer [`402`](/docs/api/#error-responses), and [agent-access](/docs/agent-access/) tools refuse to run; settings and log-out stay reachable. Self-hosted instances have billing disabled unless you set `STRIPE_SECRET_KEY` — see [Self-hosting](/docs/self-hosting/#environment-variables).
