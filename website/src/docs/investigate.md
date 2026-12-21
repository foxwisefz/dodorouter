---
title: Investigate a request
description: Find a request by ID, follow a fallback and compare an edited prompt with the original.
section: Dashboard
order: 12
---

# Investigate a request

Open **Conversations → Search requests** and paste the full request ID into **Request ID**. You can also press **⌘K** or **Ctrl+K**, paste the request ID and press **Enter**. Only requests belonging to your account appear.

## Start with an incident

From **Overview → Recent incidents**, choose **Investigate**. The link pins the route and time window. The total includes every completed production request on that route within the window. The list shows only failures and successful fallbacks, newest first, 20 per page. A single conversation can have several affected requests. Requests without a session ID have a **Request** link only.

Choose **Conversation** to see the selected request on the conversation clock. **Where did the wait go?** shows up to six requests, including the selected one when available. Overlapping bars represent concurrent work. Adding their durations would double-count the overlap. A writer and speech request are linked only when the trace records the relationship.

**First audio at router** and **First app playback** are separate milestones measured from the start of the trace. Only the application can acknowledge playback. A missing acknowledgment leaves playback unknown. Select a timeline event to inspect its request and attempts where available. Open the full request for provider details, then use **Back** to return to the investigation.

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

Open **Trace** and choose an attempt in the waterfall to inspect the recorded headers, payload and timing. The bars share a scale from the first recorded start to the final finish. Gaps show elapsed time between attempts. If a timestamp is missing, the chart compares durations from a common origin. **First byte** includes upload time. The total includes work outside the attempts.

## Compare request fields

Choose **Changes**, then select an attempt to compare its outbound request against the saved baseline. For HTTP requests DodoRouter stores a normalized body and captured client headers. The original client body is unavailable. Look under **Recorded policy decisions** for pre-conversion values and reasons when DodoRouter preserved them. **No policy edits recorded** means DodoRouter has no reportable policy actions for this request. Routing and format conversion can still change the payload.

Fields are matched by JSON path, including array positions. For example, `/messages/0/content` points to the first message's content. A field absent at one path may have moved during format conversion. **Absent** differs from an explicit JSON `null`. **Redacted** and **Truncated** indicate incomplete evidence. An unreadable capture produces no field comparison. The view lists up to 200 differences per section and shortens long values in the list. Inspect the side-by-side captures for the complete stored values.

## Try a different answer

Choose **Edit in Playground** on a saved text request. Review the latest user text, system instructions, provider key and model. The draft omits earlier turns, files, tool arguments and custom headers. **Original answer** shows saved response text when available. For a comparison using the stored request, use **Replay** on eligible requests.

**Send** contacts the selected provider directly and may incur charges. The router determines where the test is logged. Its fallback chain does not run. Use **Ask again** after changing the model to compare another answer, or start an [evaluation](/docs/evaluations/) from the original request.

## Navigate by keyboard

Press **⌘K** or **Ctrl+K** to see actions for the current page and workspace destinations. Paste an ID or type `session:AzVrM9010gMi`, `recording:` followed by a recording ID, or `request:` followed by a request ID. A bare UUID defaults to request search. Use the arrow keys and Enter to choose another result. A unique session or recording opens directly. Shared session IDs open in Conversations. Choose an application if prompted.

In request search, Conversations and Captures, **J** and **K** select the next and previous visible row. **Enter** opens it and **C** copies its ID. Press **T** for the trace of a selected request, **F** to focus a list search, or **?** for shortcut help. On request details, **Esc** returns to the previous view.
