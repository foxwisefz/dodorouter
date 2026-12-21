---
title: Trace context across a reconnect
navTitle: Context continuity
description: Link client timeouts, provider restarts and transcript exclusions without sending conversation content.
order: 8.45
---

# Trace context across a reconnect

A voice call can survive a reconnect while the model loses the earlier conversation. Use this `continuity.v1` convention to establish what the app knew at each step. The [application events API](/docs/api/events/) accepts these as ordinary events. When you open the conversation or request findings through MCP, DodoRouter checks the available evidence. No background judge runs.

## Send from the backend

Use `POST /r/:router_slug/v1/events` with a router key. Download [dodo_events.ex](/sdk/elixir/dodo_events.ex) and [reconnect.exs](/sdk/elixir/reconnect.exs) into the same directory. Run this locally in IEx to inspect three synthetic batches without sending anything.

```elixir
{[live, phone, audit], _} = Code.eval_file("reconnect.exs")
IO.inspect([live, phone, audit])
```

In Phoenix, prepare events at capture and send them on a supervised worker. For example, given a prepared batch and a configured route URL, submit one batch with Req.

```elixir
Req.post(route_url <> "/v1/events",
  auth: {:bearer, System.fetch_env!("DODO_ROUTER_KEY")},
  json: batch
)
```

Keep credentials off the phone. Validate device reports against the authenticated owner, memory device and channel. Use opaque references scoped to that boundary. Omit transcript text, raw database keys, fact names, provider handles and credentials.

## Identity and time

- Use the same opaque `session_id` as the voice request across a verified logical call. Without a reliable call ID, start a separate session. Never link by time proximity alone.
- Set `attributes.schema` to `continuity.v1`. Include `leg_id` for the Walkbot voice leg and `context_id` for one upstream connection. Mint a new context ID even when reconnecting within a leg or resuming provider state.
- Set `occurred_at` to the observation time in ISO 8601 with a timezone. For asynchronous availability events this is the instant the policy was observed or the counts were measured. Delivery can happen later. Never backdate a later query to the reconnect.
- Give each observation a unique `event_id`. Reuse the prepared event on retry. On the same router and session a duplicate ID is ignored. Send new evidence under a new ID. Use `cause_id` to reference a known causal event, even if it arrives later. Use IDs to resolve ties.

## Three events

All fields below go in `attributes` unless specified otherwise.

| Event | Fields |
|---|---|
| `context.lost` | Report `source` and `reason` as observed, such as `server` and `channel_left`. The old context ID identifies the lost connection. |
| `context.started` | Report `connection` as `fresh`, `resumed` or `unknown`. Include `previous_context_id` on reconnect when known. Link the loss with top-level `cause_id` when established. |
| `memory.availability` | Use the new context ID, `source_context_id` for the earlier connection and `channel: "transcript"`. Emit one observation per source context and evidence kind. |

**Restoration.** On `context.started`, set `resume_requested` to true or false when known. Omit it when unknown. Separately report `restoration` as `unknown` by default, `none` for confirmed absence, `partial` for confirmed partial coverage or `confirmed` for explicit provider confirmation of restoration. A successful connection or a resumption attempt alone proves no coverage. Even confirmed restoration does not establish that every turn survived. Record specific restored references only when independently known.

**Policy.** Emit `kind: "policy"` with `eligibility` of `eligible`, `excluded` or `unknown` and a reason such as `active_conversation`. Link to the new start. For a rule known at connection time, reuse the exact start timestamp for the policy observation. If the policy was only established later, timestamp it honestly. Later policy observations leave the reconnect finding incomplete. Eligible means searchable under the rule, with indexing still a separate question.

**Counts.** Emit `kind: "counts"` linked to the policy, with `measurement` of `at_reconnect` or `retrospective`. Use the former only for an actual reconnect-time observation with the same timestamp as the connection start. Use nonnegative `passages` and `embedded` counts for that source and scope, counting only embeddings matching the current passage revision and model. Omit unknown counts. Zero means measured zero.

**Device evidence.** Forward an optional `client.mic_ack_timeout` event through the backend. If the phone and server share its ID, reference it from the loss event's top-level `cause_id`. If the cause is uncertain, omit the causal link and correlate by leg and context. For late reports without a shared event ID, include `related_loss_event_id` in the diagnostic attributes when known. Preserve the original server observation. Use a single reliable clock for elapsed time.

## Check the Arabic lesson fixture

Read `get_memory_findings` and `get_application_events` for session `s_82` with `logs:read` and `logs:read_bodies` in a test workspace. Follow all pages. The fixture illustrates the following interpretation with synthetic times.

> The phone reported a microphone acknowledgement timeout. A fresh connection started 5.4 seconds later in the same logical call. Transcript retrieval excluded the preceding connection. Restoration was unconfirmed. A later inspection found 20 passages with 20 current embeddings. Indexing at reconnect is unknown.

This establishes a potential continuity gap. It cannot establish whether a specific answer suffered. A paid judge would need separately authorized, relevant content. Neither a judge nor a replay runs when you submit these events.

Passage-level tracing can follow with an opaque passage reference and `last_seq`, plus the embedding model for each revision. Defer fact history until immutable revision IDs and supersession links exist.

## Interpret a finding

Open **Conversations** and choose a memory badge. A new connection with a declared previous context, a fresh start and an exclusion of that earlier context at the same instant raises **Continuity risk**. A **Continuity gap** requires explicit `restoration: "none"` plus exclusion. Both concern the two reported paths only. A recovery duration requires a causal link from the timeout through the loss to the start. Report a related timeout separately when the cause is uncertain.

Ambiguous IDs, missing policy evidence or a partial reconnect history can leave the result unknown. Use unique event IDs across all routes sharing the session. The reader considers the most recent 2,000 memory, context and timeout observations. A late event can change the result. Refresh after it arrives. An observed or eligible path is no guarantee that a particular passage reached the model.

## Optional memory operations

Send these as additional events on the same session. Use `attributes.schema = "continuity.v1"` and opaque, immutable revision IDs that uniquely identify a scoped passage version or fact version across the session. The revision ID must change after a correction. Reuse an ID across operations only for the identical revision.

| Observation | Evidence |
|---|---|
| `memory.written`, `memory.indexed` | Set `revision_id`. When one write precedes a recall with matching `expected_revision_id` and the first observed indexing follows it, inspect a possible indexing race. Text search may still have worked. |
| `memory.recall.requested` | Optional `expected_revision_id` identifies a known relevant revision. Omit it when unknown. |
| `memory.recall.completed` | Supply `selected_ids`, optional candidate IDs and scores, or `status: "timeout"`. |
| `memory.supplied` | Point `cause_id` to the completion. Supply `supplied_ids`. Only set `complete: true` for the full list. A selected revision absent from a complete report raises a finding. |
| `memory.corrected` | Set `revision_id` and `supersedes`. Supplying an earlier version after correction merits review, especially if the question asks for current information. |
| `memory.failed` | Report an operation failure and a safe reason code. |

Lists used for comparison must contain at most 100 distinct nonempty IDs. Use the Memory filter to inspect raw observations, including candidates and scores. These checks cannot establish semantic relevance or whether retrieval should have been attempted.
