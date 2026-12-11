---
title: Investigate a request
description: Find a request by ID, follow a fallback and compare an edited prompt with the original.
section: Dashboard
order: 12
---

# Investigate a request

Open **Logs** and paste the full request ID into **Request ID**. You can also press **⌘K** or **Ctrl+K**, paste the request ID and press **Enter**. Only requests belonging to your account appear.

## Find a pattern

Filter by the exact session ID, provider slug or model ID. Provider and model refer to the final step. Choose **Failed or recovered** to include requests saved by a fallback. A failed attempt's provider can differ from the provider that delivered the answer.

Each page shows up to 100 rows. Choose **Older requests** to move back in time. Older pages stay in place as new requests arrive. Use your browser’s Back button to revisit the previous page, or **Newest requests** to resume live updates. **Back** from a request restores its list filters. Incident links can include a fixed UTC window, including the start and excluding the end.

| Key | Action |
| --- | --- |
| F | Focus request ID |
| J / K | Select the next or previous request |
| Enter | Open the selection |
| T | Show Trace |
| C | Copy the selected or open request ID |
| Esc | Return from request details |
| ? | Show or hide the list of shortcuts in Logs |

## Follow the route

Open **Trace** and select an attempt in the route summary to inspect the recorded headers, body and timing. **Changes** groups the fields DodoRouter dropped or rewrote. Expand **Compare recorded values** when available. If DodoRouter didn't record the replacement, inspect the full attempt for more context. An unchanged payload alone cannot tell you whether delivery succeeded.

## Try a different answer

Choose **Edit in Playground** on a saved text request. Review the latest user text, system instructions, provider key and model. The draft omits earlier turns, files, tool arguments and custom headers. **Original answer** shows saved response text when available. For a comparison using the stored request, use **Replay** on eligible requests.

**Send** contacts the selected provider directly and may incur charges. The router determines where the test is logged. Its fallback chain does not run. Use **Ask again** after changing the model to compare another answer, or start an [evaluation](/docs/evaluations/) from the original request.
