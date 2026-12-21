# Homepage copy deck

Historical Phase 1 prototype. The [current homepage](../website/src/_includes/marketing-home.njk) leads with “See how customers experience your AI app.” Its primary action plays a fictional conversation. The blind comparison follows the interruption diagnosis. The original copy below records the earlier model-switch concept.

Quoted text is proposed visitor-facing copy. Bracketed directions are production notes. The demonstration is fictional. The site must label it before the first play. All sample figures below are illustrative and must stay out of customer claims, search snippets and social previews.

## Navigation

DodoRouter　·　How it works　·　Integrations　·　Docs　·　Pricing　·　Sign in

## Hero

> # Would you ship the new model?
>
> Try it on conversations from your app. Compare the answers, the wait and the cost before you switch.
>
> **Try a blind comparison**　　Connect your app
>
> Interactive example · No signup or API key needed

[Primary action scrolls directly to the playable example. Secondary action opens the first-request guide. No autoplay. Keep the first play control visible beside or immediately below the hero.]

## 1 · Hear the problem

> ## Every request succeeded. So why the long pause?
>
> “Tell me a story about two brothers who find a lunchbox train. It only runs when they disagree.”
>
> **Hear the wait**　　Read transcript
>
> Fictional example · Prepared audio and simulated timing

[Start the clock when the writing request begins. Offer “Skip wait” while silence plays. Keep the transcript and timeline usable without audio. End this earlier trace with a cue labeled “Audio ready”. Do not play either comparison clip here. The two blind samples are fresh runs of this prompt. Reusing the original trace would give away the control.]

> The first audio was ready after 4.2 seconds.
>
> **See where the time went**

[Illustrative timeline. Show event times from a shared origin. The writer can keep generating after synthesis starts.]

| Event | Time |
| --- | ---: |
| Writing starts | 0.0 s |
| First sentence ready | 3.3 s |
| Narration starts | 3.3 s |
| First audio ready | 4.2 s |

> Over three seconds passed before the narrator had a sentence to read. What if we changed the writer?

## 2 · Change one thing

> ## Your traffic is your benchmark.
>
> Start with a story someone actually asked for. DodoRouter brings the captured prompt and available context into the comparison. Keep the same narrator. Try a different writer.
>
> **Preview comparison**

[Show one compact proposal. The public example uses descriptive names so it makes no claim about real models. In the app, use actual settings and an estimate based on the user's connections.]

> **One story, two writers**
>
> We ran both writers again with the same prompt, voice and speech settings. Listen to the opening 30 seconds of each version.
>
> **Listen blind**
>
> Both clips are ready. Playing them is free.

## 3 · Give the visitor a vote

> ## Which version would you rather hear?
>
> Each version includes the wait before the first word.
>
> **Play A**　　**Play B**
>
> Prefer A　　Prefer B　　No preference
>
> **Reveal the writers**

[Randomize the labels once per visit. Preserve the choice when replaying. Offer the same transcript, stop and skip controls on both sides. A visitor can reveal without voting. Keep identities, prices and numbers hidden until reveal.]

## 4 · Reveal the tradeoff

[Select exactly one headline from the visitor's own choice.]

| Choice | Headline |
| --- | --- |
| Faster alternative | You picked the faster storyteller. |
| Current writer | You liked the original, even with the wait. |
| No preference | You had no preference. Would the wait or the price decide it? |
| Skipped vote | Here's what changed between the two versions. |

> **One story · Illustrative results**
>
> | | Current writer | New writer |
> | --- | ---: | ---: |
> | First audio ready | 4.8 s | 1.2 s |
> | Writing and narration, estimated list cost | $0.042 | $0.031 |
> | Voice | Same | Same |
>
> The new version had audio ready 3.6 seconds sooner. That's one story. Would you make the same choice on ten more?
>
> **Review the change**　　Listen again

[Retain the A/B labels alongside the identities. Show the visitor's actual vote. Never fabricate an aggregate preference or call one story a benchmark win. Use the measured wait and list cost of the tested opening, never the price of an entire story.]

## 5 · Make the change concrete

> ## Know exactly what you're changing.
>
> **Story writing**　Current writer → New writer
>
> **Unchanged**　Narrator, voice settings and provider connection
>
> In DodoRouter, a comparison leaves production alone. Review the proposed route, apply it when you're ready or keep what you have.
>
> **Try it on my app**　　Keep the current writer
>
> Sample routing draft · Nothing here changes production

[The keep action acknowledges the choice and offers a replay. The other action begins setup. Do not put a simulated “Apply to production” button on the public site.]

> After a switch, look at fresh conversations. Check how long replies take, what they cost and where requests failed. You can review a previous routing configuration and restore it.

[Hold a personalized before-and-after card until the verification gate in the contract passes.]

## 6 · Show the range

> ## What would you change in your app?
>
> **Customer support**　Would a shorter prompt still explain the refund policy correctly?
>
> **Coding agents**　Could a smaller model read the test log and find the same failing line?
>
> **Voice assistants**　Would a different writer get the first sentence out sooner?
>
> **Explore examples**

[Link each example to an actual walkthrough before publication. Otherwise omit the link.]

## 7 · Delegate the investigation

> ## Ask from your editor.
>
> **You**　There's a new model. Try it on five recent stories. Keep the narrator and show me the price first.
>
> **Agent**　I found five examples. I'll run both writers on each one. Here are the requests, the voice settings and the estimated cost. Want me to run it?
>
> **You**　Go ahead.
>
> **Agent**　Your blind comparison is ready. Listen before I tell you which writer is which.
>
> **Connect your coding agent**
>
> Give your agent access over MCP. You choose what it can read and whether it can run paid experiments.

[Illustrative exchange. Include a real estimate and a private review link in the interactive version only when available. If a voice is missing, ask the user to choose a test voice or compare writing alone.]

## 8 · Explain setup and trust

> ## Start with one request.
>
> Connect a provider you already use. Point your app at a DodoRouter route. Send one request and open its trace.
>
> **Connect your app**　　See supported providers
>
> **Using a coding tool yourself?** Route its calls through DodoRouter to inspect sessions and spend. **See coding tool setup**
>
> **What happens if a provider fails?** Choose the order in which DodoRouter tries eligible models on a route and inspect each attempt in the trace.
>
> **How do calls stay together?** Send a shared session ID and link related requests. Add playback events when you need to know what the device played.

## 9 · Pricing and close

> ## Bring your own provider accounts.
>
> **Hosted**　$99 per developer per month. We handle deployment and updates. Your providers bill model usage separately, including paid experiments.
>
> **Self-hosted**　Run DodoRouter on your infrastructure under the O'Saasy License. You manage hosting and updates.
>
> **Get started**　　Read the self-hosting guide
>
> ## The next time a model comes out, you'll know how to decide.
>
> **Try a blind comparison**

## Search and sharing

**Page title** — DodoRouter · Compare AI models on your own traffic

**Description** — Replay real requests, compare quality, latency and cost, and review a routing change before you ship it. Keep your existing provider accounts.
