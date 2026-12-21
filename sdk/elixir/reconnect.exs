# Synthetic fixture. No network calls. In production mint scoped opaque IDs,
# persist prepared batches for retries and use actual observation times.
Code.require_file("dodo_events.ex", __DIR__)

session = "s_82"

event = fn id, name, time, leg, context, cause, attrs ->
  common = %{"schema" => "continuity.v1", "leg_id" => leg, "context_id" => context}
  links = [event_id: id, occurred_at: "2026-12-22T" <> time <> "Z"]
  links = if cause, do: Keyword.put(links, :cause_id, cause), else: links
  DodoEvents.prepare(name, Map.merge(common, attrs), links)
end

initial =
  event.("e1", "context.started", "09:00:00", "l1", "c1", nil, %{
    "connection" => "fresh",
    "resume_requested" => false,
    "restoration" => "unknown"
  })

# The phone and backend share a diagnostic ID. Only the backend posts to Dodo.
timeout =
  event.("e2", "client.mic_ack_timeout", "09:02:00", "l1", "c1", nil, %{
    "source" => "ios"
  })

lost =
  event.("e3", "context.lost", "09:02:00.100", "l1", "c1", "e2", %{
    "reason" => "channel_left",
    "source" => "server"
  })

fresh =
  event.("e4", "context.started", "09:02:05.400", "l2", "c2", "e3", %{
    "previous_context_id" => "c1",
    "connection" => "fresh",
    "resume_requested" => false,
    "restoration" => "unknown"
  })

# Capture the applied rule now. Queue delivery without blocking voice setup.
policy =
  event.("e5", "memory.availability", "09:02:05.400", "l2", "c2", "e4", %{
    "kind" => "policy",
    "source_context_id" => "c1",
    "channel" => "transcript",
    "eligibility" => "excluded",
    "reason" => "active_conversation"
  })

# A later inspection can establish counts only at the time of that inspection.
counts =
  event.("e6", "memory.availability", "09:12:00", "l2", "c2", "e5", %{
    "kind" => "counts",
    "source_context_id" => "c1",
    "channel" => "transcript",
    "measurement" => "retrospective",
    "passages" => 20,
    "embedded" => 20
  })

# Grouped here for testing. Flush each observation independently when ready.
[
  DodoEvents.batch(session, [initial, lost, fresh, policy]),
  DodoEvents.batch(session, [timeout]),
  DodoEvents.batch(session, [counts])
]
