defmodule DodoRouter.Traces.Continuity do
  @moduledoc "Derive reconnect evidence at read time, including late device and indexing observations."
  import Ecto.Query
  alias DodoRouter.{Repo, Routers.Router, Traces.Event}

  @names ~w(context.started context.lost client.mic_ack_timeout memory.availability)
  @limit 2000
  defp query(scope, ids, sessions) do
    from e in Event,
      join: r in Router,
      on: r.id == e.router_id,
      where:
        r.user_id == ^scope.user.id and r.id in ^ids and e.session_id in ^sessions and
          (e.name in ^@names or like(e.name, "memory.%")),
      order_by: [desc: e.occurred_at, desc: e.id],
      limit: @limit + 1,
      select:
        struct(e, [
          :session_id,
          :router_id,
          :event_id,
          :cause_id,
          :occurred_at,
          :name,
          :attributes
        ])
  end

  def fetch(scope, ids, session) when is_binary(session) and byte_size(session) in 1..255 do
    case Repo.all(query(scope, ids, [session])) do
      [] ->
        {:error,
         "No memory or context events in this conversation. Send continuity.v1 observations first."}

      events ->
        {:ok, report(events)}
    end
  end

  def fetch(_, _, _), do: {:error, "Choose a session."}

  def badges(_, _, []), do: %{}

  def badges(scope, ids, sessions) do
    rows = Repo.all(query(scope, ids, sessions))
    partial = length(rows) > @limit

    rows
    |> Enum.group_by(& &1.session_id)
    |> Map.new(fn {session, events} ->
      status = if partial, do: "partial", else: report(events).status

      {session,
       case status do
         "gap" -> "Continuity gap"
         "risk" -> "Continuity risk"
         "unknown" -> "Check continuity"
         "issue" -> "Memory issue"
         _ -> "Memory evidence"
       end}
    end)
  end

  def report(events) do
    partial = length(events) > @limit

    rows =
      events
      |> Enum.take(@limit)
      |> Enum.sort_by(&{DateTime.to_unix(&1.occurred_at, :microsecond), &1.event_id})

    valid =
      Enum.filter(rows, fn e ->
        a = e.attributes
        a["schema"] == "continuity.v1" and ref?(a["context_id"]) and ref?(a["leg_id"])
      end)

    by_id = Enum.group_by(valid, & &1.event_id)
    children = Enum.group_by(valid, & &1.cause_id)
    related = Enum.group_by(valid, & &1.attributes["related_loss_event_id"])
    starts = for e <- valid, e.name == "context.started", do: e
    contexts = Enum.group_by(starts, & &1.attributes["context_id"])

    reconnects =
      for e <- starts, Map.has_key?(e.attributes, "previous_context_id") do
        reconnect(e, by_id, children, related, contexts, partial)
      end

    issues = findings(rows)

    status =
      Enum.find(~w(gap risk unknown), fn status ->
        Enum.any?(reconnects, &(&1.status == status))
      end) ||
        cond do
          issues != [] -> "issue"
          Enum.any?(rows, &(&1.name == "context.lost")) and reconnects == [] -> "unknown"
          true -> "observed"
        end

    %{
      session_id: hd(rows).session_id,
      status: status,
      partial: partial,
      reconnects: reconnects,
      issues: issues,
      observations: length(rows)
    }
  end

  # Join immutable revision references within one scoped session. Missing events
  # never establish an omission, and a revision may have several index attempts.
  defp findings(rows) do
    grouped = Enum.group_by(rows, & &1.event_id)

    memory =
      Enum.filter(rows, fn e ->
        e.attributes["schema"] == "continuity.v1" and grouped[e.event_id] == [e]
      end)

    revisions = Enum.group_by(memory, &{&1.name, &1.attributes["revision_id"]})
    corrections = Enum.group_by(memory, & &1.attributes["supersedes"])
    calls = Map.new(memory, &{&1.event_id, &1})

    Enum.flat_map(rows, fn e ->
      a = e.attributes
      expected = a["expected_revision_id"]

      cond do
        e.name == "memory.failed" ->
          [issue("failed", e, [])]

        e.name == "memory.recall.completed" and a["status"] == "timeout" ->
          [issue("timeout", e, [])]

        calls[e.event_id] != e ->
          []

        e.name == "memory.recall.requested" and ref?(expected) ->
          with [w] <- revisions[{"memory.written", expected}],
               [i | _] <- revisions[{"memory.indexed", expected}],
               true <- earlier?(w, e) and earlier?(e, i) do
            [issue("indexing_race", e, [w, i])]
          else
            _ -> []
          end

        e.name == "memory.supplied" and refs?(a["supplied_ids"]) ->
          omitted =
            case calls[e.cause_id] do
              %{name: "memory.recall.completed", attributes: %{"selected_ids" => selected}} =
                  result ->
                if a["complete"] == true and refs?(selected) and before?(result, e) and
                     selected -- a["supplied_ids"] != [] do
                  [issue("omitted_selection", e, [result])]
                else
                  []
                end

              _ ->
                []
            end

          stale =
            for id <- a["supplied_ids"],
                c <- Map.get(corrections, id, []),
                c.name == "memory.corrected",
                ref?(c.attributes["revision_id"]),
                c.attributes["revision_id"] != id,
                earlier?(c, e),
                do: c

          if stale == [], do: omitted, else: [issue("stale_revision", e, [hd(stale)]) | omitted]

        true ->
          []
      end
    end)
  end

  defp refs?(ids),
    do: is_list(ids) and length(ids) <= 100 and Enum.uniq(ids) == ids and Enum.all?(ids, &ref?/1)

  defp earlier?(a, b), do: DateTime.compare(a.occurred_at, b.occurred_at) == :lt

  defp issue(kind, e, refs),
    do: %{
      event_id: e.event_id,
      at: e.occurred_at,
      kind: kind,
      related_ids: Enum.map(refs, & &1.event_id)
    }

  defp reconnect(start, by_id, children, related, contexts, partial) do
    a = start.attributes
    previous = a["previous_context_id"]

    loss =
      one(by_id[start.cause_id], fn e ->
        e.name == "context.lost" and e.attributes["context_id"] == previous and before?(e, start)
      end)

    phone = loss && one(by_id[loss.cause_id], &device?(&1, loss))
    late = loss && one(related[loss.event_id], &device?(&1, loss))

    policy =
      one(children[start.event_id], fn e ->
        matches?(e, a, "policy") and before?(start, e)
      end)

    restoration = known(a["restoration"], ~w(confirmed partial none))
    connection = known(a["connection"], ~w(fresh resumed))
    eligible = known(policy && policy.attributes["eligibility"], ~w(eligible excluded))

    unique =
      ref?(previous) and previous != a["context_id"] and
        length(Map.get(contexts, previous, [])) <= 1 and contexts[a["context_id"]] == [start] and
        Enum.all?([start, loss, policy, phone] |> Enum.reject(&is_nil/1), fn e ->
          by_id[e.event_id] == [e]
        end)

    status =
      cond do
        partial or not unique or eligible == "unknown" or
            DateTime.compare(policy.occurred_at, start.occurred_at) != :eq ->
          "unknown"

        eligible == "eligible" or restoration == "confirmed" ->
          "observed"

        restoration == "none" ->
          "gap"

        connection == "fresh" or restoration == "partial" ->
          "risk"

        true ->
          "unknown"
      end

    reports =
      if policy && unique,
        do:
          Enum.filter(children[policy.event_id] || [], fn e ->
            matches?(e, a, "counts") and before?(policy, e) and by_id[e.event_id] == [e]
          end),
        else: []

    %{
      status: status,
      context_id: a["context_id"],
      previous_context_id: if(ref?(previous), do: previous),
      started_at: start.occurred_at,
      connection: connection,
      restoration: restoration,
      resume_requested: if(is_boolean(a["resume_requested"]), do: a["resume_requested"]),
      eligibility: eligible,
      reason: if(policy && ref?(policy.attributes["reason"]), do: policy.attributes["reason"]),
      event_id: start.event_id,
      loss_id: loss && loss.event_id,
      policy_id: policy && policy.event_id,
      timeout_id: phone && phone.event_id,
      related_timeout_id: late && late.event_id,
      recovery_ms:
        if(unique && phone, do: DateTime.diff(start.occurred_at, phone.occurred_at, :millisecond)),
      at_reconnect: measurement(reports, "at_reconnect", start),
      audit: measurement(reports, "retrospective", start)
    }
  end

  defp measurement(rows, kind, start) do
    rows
    |> Enum.reverse()
    |> Enum.find_value(fn e ->
      attrs = e.attributes
      p = attrs["passages"]
      n = attrs["embedded"]

      if attrs["measurement"] == kind and is_integer(p) and p >= 0 and is_integer(n) and n >= 0 and
           n <= p and
           (kind == "retrospective" or DateTime.compare(e.occurred_at, start.occurred_at) == :eq) do
        %{passages: p, embedded: n, observed_at: e.occurred_at, event_id: e.event_id}
      end
    end)
  end

  defp matches?(%{name: "memory.availability", attributes: b}, a, kind),
    do:
      b["kind"] == kind and b["channel"] == "transcript" and b["leg_id"] == a["leg_id"] and
        b["context_id"] == a["context_id"] and b["source_context_id"] == a["previous_context_id"]

  defp matches?(_, _, _), do: false

  defp device?(e, loss),
    do:
      e.name == "client.mic_ack_timeout" and
        e.attributes["context_id"] == loss.attributes["context_id"] and
        e.attributes["leg_id"] == loss.attributes["leg_id"] and
        before?(e, loss)

  defp one(rows, fun) do
    case Enum.filter(rows || [], fun) do
      [only] -> only
      _ -> nil
    end
  end

  defp before?(a, b), do: DateTime.compare(a.occurred_at, b.occurred_at) != :gt
  defp known(value, values), do: if(value in values, do: value, else: "unknown")
  defp ref?(v), do: is_binary(v) and byte_size(v) in 1..255 and String.trim(v) != ""
end
