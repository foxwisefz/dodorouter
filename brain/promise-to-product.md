# The promise-to-product contract

Companion to the [product narrative](product-narrative.md) and [homepage copy](homepage-copy.md). Reviewed against the repository on 20 December 2026. This is a planning baseline. A feature in source still needs verification on the deployed version before the website directs customers to it.

**Show** means there is a concrete path in the product. **Qualify** means the condition belongs next to the claim. **Hold** means keep the claim off the live site until its acceptance check passes. A prepared public example is always labeled, even when the underlying capability is available.

## What we can promise

| Visitor-facing promise | Status and evidence | How to prove it before launch |
| --- | --- | --- |
| “See related calls in one conversation.” | **Qualify.** [Event and trace contract](../website/src/docs/api/events.md). Shared session IDs group calls. Parent or cause IDs establish links. | Send a writer and speech request through different routers. They appear together with their relationship. Remove that relationship and confirm we show uncertainty. |
| “Hear the wait before the first word.” | **Qualify.** [Timing definitions](../website/src/docs/pipeline-experiments.md) and [player](../assets/js/experience_review.js). The review recreates writer dispatch to first available audio, excluding experiment queues. | Introduce a slow clip download. The measured wait starts after decoding. Switching or skipping stops the old sample. A missing measurement is labeled unavailable. |
| “See what played on the device.” | **Qualify.** [Playback evidence](../website/src/docs/api/events.md) requires application acknowledgments. | Play one segment and discard another. The acknowledged segment appears as played. Remove acknowledgments and verify the view no longer claims playback. |
| “Try another writer on your own examples.” | **Qualify.** [Discovery](../lib/dodo_router/pipelines/sources.ex) and [planner](../lib/dodo_router/pipelines/experiences.ex) use eligible recent captured prompts. | Try a linked session, an untagged request and an ambiguous cast. Only the clear link supplies automatic narration. For the others offer writing alone or an explicitly selected test voice. |
| “Preview what you'll run and what it could cost.” | **Show.** [Trial estimates](../lib/dodo_router/pipelines/trials.ex) include control and challenger. | Inspect sample count, model, reasoning, voice, connections, omissions and estimated maximum list cost. Preview makes zero provider calls. An over-budget proposal cannot start. |
| “Choose before you see the names.” | **Show.** [Blind review](../lib/dodo_router_web/live/experience_review.ex) and [results](../lib/dodo_router_web/live/traffic_study.ex). | Listen, vote and reopen. Preserve labels and votes. Reveal shows actual wins, losses, ties, completed pairs and price. An omitted vote or failed take cannot become a win. Keep model names out of trial titles. |
| “Review the exact routing change.” | **Qualify.** [Draft eligibility](../lib/dodo_router/pipelines/trials.ex) and [routing history](../lib/dodo_router/routers/routing_version.ex). | For a completed comparison against one unchanged writer step, inspect the diff. Nothing changes until Apply. A stale route or prompt-only change cannot be published as the tested switch. Restore a prior configuration through a reviewed draft. |
| “Ask your coding agent to investigate.” | **Qualify.** [MCP guide](../priv/agent/evals_guide.md) and [tools](../lib/dodo_router/pipelines/tools.ex). Authorized clients only. | Discover with read access. Estimate a specific proposal. Reject an unapproved or stale run. With approval, return the private review URL. Previewing the production diff leaves routing untouched. |
| “Connect your app with your existing provider accounts.” | **Show.** [First request](../website/src/docs/quickstart.md) and [supported providers](../website/src/docs/providers.md). | Follow the guide with a new account. Verify the first request appears with the serving model and assigned connection. Explain any SDK changes needed for the chosen protocol. |

## Claims to earn

| Hold this promise | What must exist first | Honest wording today |
| --- | --- | --- |
| “Replay exactly what your users experienced.” | App events, device evidence and synchronized media for that example. Counterfactual behavior still requires assumptions. | “Compare the generated replies and their measured wait.” |
| “Dodo understands your entire application automatically.” | Named application and route membership, reliable linkage, visible coverage gaps and a correction path. | “Dodo finds related calls when your app links them.” |
| “We'll tell you when a better model arrives.” | Catalog change detection, workload matching, controlled comparison and a notification policy. | “Try a new model on recent requests.” |
| “We verified that switching improved production.” | A route version tied to live outcomes, comparable windows, adequate coverage and visible confidence limits. | “Inspect fresh conversations after you switch.” |
| “Run policy experiments without integrating your app.” | Application participation for decisions such as tool execution, buffering and interruption. | “Use an [external replay adapter](../website/src/docs/application-replay.md) to test your own logic.” |

## Prototype acceptance script

Use one story and two prepared replies. A visitor should be able to complete this in a single page without credentials, a provider key or a bill.

1. **Discover the delay.** Play the original interaction with three listener turns and narration at nine seconds. Seek by transcript and replay the interruption. Check that the breakdown distinguishes discarded work, restart, writing and speech. The initial recording uses a different opening from both fresh runs. Ask which stage they would change.
2. **Inspect the proposal.** The visitor can identify the one changed setting and what stays fixed. The page says the samples are prepared. No fabricated loading or fake provider work.
3. **Listen.** The visitor can start either clip, skip silence, read a transcript, stop or switch. Download and decoding are outside the simulated clock. Replaying never changes the A/B assignment.
4. **Decide.** Exercise both choices, no preference and no vote, each with both label assignments. The reveal names the correct writer every time. A tie, a skipped vote and a win have different meanings.
5. **Review.** The visitor can describe the proposed diff, keep the original or open setup. No demo control can affect a live route. The reveal admits that one example cannot establish a general improvement.
6. **Repeat with real data.** In a seeded account, find the equivalent comparison from Experiments. Expose gaps in the trace. Show a paid confirmation and an independent production approval. Repeat with missing speech links and an expired connection. Never choose a substitute credential.

### Measurement rules

- Use one clock and one boundary per number. On the site, time zero is writer dispatch. Call the demo metric **first audio ready**. Only call a metric **device playback** when the client confirms it.
- Compare the rerun control and challenger on the same examples. A comparison of two configurations does not isolate which setting caused a change.
- Label list cost separately from amounts actually billed. Include all tested stages. A clip duration alone does not bound generated tokens or synthesized characters.
- Report wins, losses, ties, unrated pairs and failures. Show the denominator next to percentages. Keep human votes and automated judgments distinct.
- For future production verification, record the deployment time, version, traffic mix, sample counts, matched time windows and baseline. Show latency distribution, error rate and cost per comparable task. Mark insufficient evidence and link to example traces. A before-and-after difference alone does not establish cause.

## Phase 9 release evidence

The customer-experience [homepage](../website/src/_includes/marketing-home.njk) uses the [Storytime player](../website/src/_includes/marketing-storytime.njk). The demo identifies a fictional application before the first play. [Sample scripts](../website/prototype/samples.js) and [audio provenance](../website/prototype/README.md) describe the prepared examples. The demonstration never posts a vote, contacts a provider or modifies a route. Its switch and rollback are simulations. Production verification is a comparison of observed windows. The homepage makes no claim that routing caused a change or that DodoRouter monitors traffic in the background.

Run `npm run build` in `website`, then `node test/launch-smoke.mjs` with `PLAYWRIGHT_CORE` and `CHROME_PATH` pointing to local installations. This exercises both label assignments, playback, the illustrative decision and JavaScript-disabled fallback. The signed-in tests in `trial_review_test.exs`, `routing_change_live_test.exs` and `opportunities_test.exs` cover the corresponding product paths.

The website deploys on pushes to main independently of the application release. Publish the app first. Check the hosted application index, a signed-in comparison, routing history and MCP discovery before releasing the website. On 21 December 2026 the signed-out production application index returned HTTP 404 while the existing planner redirected to login. The local release passed the product checks. Production parity remains unverified.

## Original handoff to Phase 2

Build the prepared example first. Reuse the playback vocabulary and timing semantics of the app. Prepare two appropriately licensed samples, transcripts, a timing manifest, the settings diff and a documented source for each cost. Verify sample identity, queue treatment and timing against the manifest. Replace any illustrative figures that disagree with the media. Run the comprehension test in the [brief](product-narrative.md) before handing the design to the application team.

| Website action | Destination for the prototype |
| --- | --- |
| Try a blind comparison | In-page example, no account |
| Connect your app / Try it on my app | [First request](../website/src/docs/quickstart.md) |
| Connect your coding agent | [Agent access](../website/src/docs/agent-access.md) |
| Route a coding tool's own calls | [Tool integrations](../website/src/docs/integrations/index.md) |
| Read about live changes | [Routing changes](../website/src/docs/routing-changes.md) |
| Get started / Self-host | [Hosted registration](https://api.dodorouter.com/users/register) or [self-hosting](../website/src/docs/self-hosting.md) |

The public homepage remains unchanged until the demonstration works, the claims above have been checked on the target release and the visitor can reach the promised next step.
