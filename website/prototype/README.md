# Blind listening prototype

Open [index.html](index.html) directly in a browser. Eleventy also publishes the shared media, samples, player and studio scripts on the homepage. The prototype HTML and workspace remain local. The comparison runs locally. Links to the documentation, login and signup leave the prototype.

The two scripts and the request in samples.js are original fiction. media.js contains their MP3 data and waveform peaks. Rendered locally with kokoro-js and the quantized Kokoro-82M v1.0 model, using am_michael for the request and af_heart for both narrations. The openings were tempo adjusted to 30 seconds. No customer traffic or provider benchmark data is included.

The public homepage leads with a separate, scripted 15-second recording in `conversation.mp3`. The listener speaks at 0, 3 and 7 seconds. The narrator starts at 9 seconds. These are original lines rendered locally with the same Kokoro model and voices, trimmed and mixed at those offsets. The mock app discards a completed take, restarts the writer and reports playback. These events illustrate the app’s own decisions. Provider success alone cannot establish playback.

The initial trace in the original prototype and both trial timings are scripted examples. Each trial starts at simulated writer dispatch, after decoding. Its wait ends at first available audio. The sample list costs add fictional writing and speech charges for that opening. Prices, trace times and script identities live in samples.js. A reload resets the vote and randomizes labels.

For a moderated session use the [Phase 1 script](../../brain/promise-to-product.md). On the original prototype the direct hero link starts the blind comparison. On the public site it plays the conversation. Open the delay breakdown to try another writer. Play the original request first to see the diagnostic path. Participant choices stay in memory. No paid request, routing action or analytics event is sent.

## Signed-in experience

Open [app.html](app.html) for the Phase 3 workspace. Start at Overview, inspect the conversation, compare writers and make a routing decision. The demo uses fictional numbers and local audio. The named models did not generate the samples. A simulated switch changes only the in-memory route. Restore creates a new demo version. There is no simulated claim of post-switch success.

Change the scenario in the sidebar or below the mobile workspace to test missing speech linkage and an expired connection. Changing scenarios or reloading discards the local decision. The two prototypes share the same recordings, so use fresh listeners to assess blind preference.

Run `node website/prototype/smoke.mjs` with Playwright Core and Chromium available. If installed externally, set `PLAYWRIGHT_CORE` to the absolute path of its index.mjs and `CHROME_PATH` to the browser executable. This optional check runs locally at desktop and mobile widths and rejects HTTP traffic.
