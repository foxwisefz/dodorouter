---
title: Listen to a replay alongside the original
navTitle: Compare conversations
description: Line up two traces, switch audio at the same instant, and measure changes in playback, interruptions and cost.
section: Dashboard
order: 11.8
---

# Compare conversations

Open a conversation timeline and choose **Compare conversations**. That conversation becomes A. Search by name, ID or route to choose B from the same application. Both saved timelines must be complete. The viewer aligns their first events and lets you switch between the two recordings when audio is available. This comparison sends no model requests. Two different conversations may have different inputs, so timing differences alone cannot establish that a model change caused an improvement.

Choose **Compare files or try an example** to open the [local comparison viewer](https://api.dodorouter.com/experiments?view=compare). The built-in example uses a simulated bedtime story. Click **Play** to see how the candidate starts playback earlier. This example has no recordings. Drop JSON and WAV files onto the player or choose **Open files**. Jump to each side’s first playback, use the previous and next controls to step through moments, and expand **All measurements** to inspect the differences.

## Listen to both versions

Run the [application replay example](/docs/application-replay/) to generate a comparison bundle and four short WAV files. The example uses synthetic chimes. In **Open files**, select the JSON file and all four WAVs together.

1. Choose **Device playback** to limit the mix to acknowledged audio. Press **Play**.
2. Switch between **A · Original** and **B · Candidate** while playing. Both traces follow one clock, so you can hear which one is still silent.
3. Drag the scrubber to pause both versions at the same moment. Select a marker and expand an event to inspect its fields. Red markers include interruptions, cancellations, errors or discarded work.
4. Read the change column as candidate minus original. A negative first playback change means the candidate started sooner.

**Source audio** plays both input and generated output at the times recorded in the trace. **Device playback** follows [playback acknowledgments](/docs/api/events/), using the same request ID and audio ID to find a confirmed range. A simulation's acknowledgment describes a prediction. Only a device report can establish actual playback.

## Compare your own traces

Use one JSON file containing `{"original": …, "candidate": …}`, with a complete timeline for each side. Alternatively select two complete JSON files with the same session ID. A single trace with `fork_at_ms` is treated as the candidate. Otherwise the first file supplied by the file picker is A. Use a bundle to make the order explicit.

Include a unique WAV basename in the `audio_file` field on each `audio.input` or `audio.output` event. The viewer also recognizes `<log_id>-input.wav` and `<log_id>-output.wav` for exported events. Provide the duration in `duration_ms`. The browser reads selected files in memory and ignores embedded audio URLs. Reloading clears the comparison. Each trace supports up to 10,000 events with offsets up to 24 hours. Select up to 16 MiB per JSON file and 128 MiB of WAV files in total.

Metrics include events at or after the candidate fork. First playback shows the session time of the first playback start in that interval. Longest silence measures the longest wait before a playback start, excluding trailing silence. Repeated requests count explicit `user.repeated` events. Missing prices or missing playback times display as a dash. Zero interruptions means none were reported.

## Check a batch of interruption policies

Expand **Simulate interruption policies** and select up to 100 distinct JSON timeline exports totaling at most 32 MiB. Each needs a `story.requested` event. The local Walkbot example uses `speech.detected` to compare cancelling pending work with letting it finish. Both policies assume 2.8 seconds of writing and 0.5 seconds of synthesis. Each mean compares with observed first playback on the sessions that have both timings. Missing playback appears first among regressions. Select a session to inspect the simulation. Use the [application SDK](/docs/application-replay/) to replace these assumptions with your own logic.
