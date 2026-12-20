# DodoRouter product narrative

Phase 1 · Editorial and product brief · 20 December 2026

**The question we want developers to bring to DodoRouter is “Would this change make my product better?”** The homepage lets them answer it once. The app lets them answer it again with their own traffic.

This is the brief for the [homepage copy](homepage-copy.md) and the [promise-to-product contract](promise-to-product.md). It builds on the [inference boundary](main.md). The customer owns the application. DodoRouter connects the calls, preserves evidence and gives the team a way to try a change.

## Who needs this most

Write for the engineer who owns an AI feature in production. They can make a model call in minutes. They can spend days discovering whether a different model would make the feature better. They're accountable for the result when a customer complains, the bill doubles or a much-hyped model disappoints.

**The moment to win** is a teammate asking, “There's a new Kimi model. Should we switch?” Today someone has to find examples, reconstruct context, write a comparison script, keep the rest of the application steady and explain what the result means. That's the work to remove.

**The person listening** may be a founder, designer or subject expert. They should be able to judge two experiences without learning what a routing step is. The person authorized to change production makes the final decision. Those can be the same person.

Developers investigating their own coding tools are a second audience. Give them a clear integration path after the demonstration. A coding agent working on a customer's application is also a way to operate DodoRouter through MCP. These are two different relationships with the product.

## Positioning

**DodoRouter helps teams decide which AI changes to ship.** Route your app's model calls through DodoRouter. Try a change on real requests, compare what people would experience, and review the exact production change before applying it.

The category is an AI gateway for teams improving production AI features. “Gateway” explains where DodoRouter sits. The decision explains why someone would pay for it.

| What the customer already has | What it leaves them asking | What we demonstrate |
| --- | --- | --- |
| A public benchmark | Will that score translate to our customers? | The same request and context run through both configurations. |
| A trace with successful calls | Why did the product still feel slow? | A timeline and the audible wait for the first sample. |
| A cheaper price per token | Does the whole interaction cost less? | Comparable list cost across the tested stages, including narration. |
| A promising experiment | Exactly what would change if we shipped it? | A reviewable routing diff with the unchanged settings visible. |

The emotional payoff is permission to say **yes, no, or we need more evidence**. A good comparison that prevents a bad switch is a successful use of DodoRouter.

## One demonstration, one decision

Use a fictional storytelling app. The child asks for a story about two brothers who find a lunchbox train powered by disagreement. Use an adult reader for the request and prepared narration for the replies. No customer recordings, customer endorsement or provider performance claims are needed.

1. **Observe.** Let the visitor feel the pause. Then show the writing request, first sentence, synthesis request and first audio on the same clock. Each call succeeded. The delay is in the experience.
2. **Experiment.** Offer one change, the writer. Keep the prompt, supported context, voice, speech settings and clip length fixed. Run the current configuration again as the control. Hide identities and prices until the listener chooses. If reasoning also changes, describe the result as a configuration comparison.
3. **Ship.** Put the listener's choice beside timing and cost. Show an exact route diff. Support keeping the current writer, reviewing the alternative and trying another example. A site visitor can inspect a sample diff. Only an authorized dashboard user can apply a real change.
4. **Verify.** The long-term promise ends when we know whether the result held in production. Today show how to inspect new conversations and restore a previous route. Hold the automatic impact report until we can connect comparable outcomes to a specific deployment.

Use voice because anyone can hear four seconds of silence. Immediately after the reveal, transfer the lesson to a support answer and a coding agent. The common unit is a customer task. The output might be a voice clip, a resolved issue or a passing test.

## Make the app keep the promise

| Visitor's question | Website action | First destination in the app | What must carry over |
| --- | --- | --- | --- |
| Why was there a pause? | Inspect the wait | Conversations | The selected example, timestamps and evidence for each stage |
| Would another writer help? | Preview comparison | Experiments → Compare experiences | The source and baseline already selected, with the proposed change and price |
| Which would I choose? | Play A, play B, vote | Blind review | Same ordering within a pair, intentional wait, skip control and a tie option |
| What am I trading off? | Reveal results | Comparison results | Vote, sample size, incomplete runs, first audio and list cost |
| What would change? | Review change | Routing draft | Exact before and after, connection labels and what stays fixed |
| Did it work? | View new conversations | Overview → Conversations | Target route and time window. A version-linked impact view is future work. |

**First visit.** Let a visitor finish the prepared comparison without signup. After “Try it on my app,” explain the shortest path to one real comparison. Connect a provider, create a route, send a request and open that request. If the visitor has no traffic yet, keep the example accessible. Never drop them into an empty chart with no next action.

**Returning visit.** Start with the user's application and the question they were answering. Preserve stable links to individual requests, existing evaluations and experiments. A route is the job the model performs. A connection is an explicitly chosen provider account. A conversation can cross routes. A comparison is evidence for a decision. Use these words consistently.

**Agent visit.** Let the developer state the question in their editor. The agent should return a concrete plan, request approval for paid work and bring back a private review link. DodoRouter should never require the developer to reproduce their application's orchestration in a second language.

## Editorial decisions

- Lead with “Would you ship the new model?” It names a decision. Use “Your traffic is your benchmark” when the source examples appear and the visitor can see why it matters.
- Give each screen one useful next action. Keep manual request selection, custom pipelines, exact model IDs and advanced settings within reach when the proposal needs correcting.
- Show the recorded configuration, what was changed and what was omitted. A plausible simulation is still a simulation. Describe it honestly.
- Keep setup, compatibility, reliability, self-hosting and pricing easy to find. They answer buying questions after the visitor has understood the value.
- Avoid claims of universal savings, production quality guarantees, exact replay of user behavior or automatic provider selection. Preserve explicit control over credentials, paid experiments and routing.

## How we'll know the story works

Run a small formative test with five engineers who ship AI features. Give them no tour. Ask each to use the demo, then give them a seeded application and say, “There's a new writer. Decide whether to switch.” Include one case where the faster answer is worse and one with missing playback evidence.

The proposed Phase 2 target is that at least four can explain what changed, make a defensible choice and identify what remains unknown without help. Every participant should know whether a click spends money or changes production. Any confusion there blocks launch. Record the first confusing screen and the amount of manual setup required.

For the app, measure time from the first eligible request to the first reviewed comparison. Count how many users reach a decision, including keeping the current route. Track paid starts, failures and production changes separately. A higher switch rate alone would tell us very little.

**Next deliverable.** Prototype the single listening comparison in [the copy deck](homepage-copy.md). Validate the story with prepared media before redesigning routes, moving navigation or promising automatic verification.
