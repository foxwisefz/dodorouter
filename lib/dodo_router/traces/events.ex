defmodule DodoRouter.Traces.Events do
  @moduledoc "Atomic, retry-safe ingestion of application observations alongside model requests."
  alias DodoRouter.{Repo, Routers.Router, Traces.Event}

  @limit 100
  @attribute_bytes 16_384
  @optional_ids ~w(span_id parent_span_id cause_id request_id)

  def ingest(%Router{} = router, events, fallback)
      when is_list(events) and length(events) in 1..@limit do
    now = DateTime.utc_now()

    events
    |> Enum.with_index()
    |> Enum.reduce_while([], fn {event, index}, acc ->
      case row(router, event, fallback, now) do
        {:ok, row} -> {:cont, [row | acc]}
        {:error, reason} -> {:halt, {:error, "Event #{index}: #{reason}"}}
      end
    end)
    |> case do
      {:error, _} = error -> error
      rows -> insert(router, Enum.reverse(rows))
    end
  end

  def ingest(_, _, _), do: {:error, "Supply between 1 and #{@limit} events."}

  defp row(router, event, fallback, now) when is_map(event) do
    session_id = Map.get(event, "session_id", fallback)
    event_id = Map.get_lazy(event, "event_id", &Ecto.UUID.generate/0)
    occurred_at = timestamp(Map.get(event, "occurred_at", now))
    attributes = Map.get(event, "attributes", %{})

    cond do
      not valid_id?(session_id) ->
        {:error, "Provide a session_id or session header."}

      not valid_id?(event["name"]) ->
        {:error, "Provide a nonempty event name of up to 255 bytes."}

      not valid_id?(event_id) or
          not Enum.all?(@optional_ids, &(is_nil(event[&1]) or valid_id?(event[&1]))) ->
        {:error, "IDs must be nonempty strings of up to 255 bytes without control characters."}

      is_nil(occurred_at) ->
        {:error, "occurred_at must be an ISO 8601 timestamp with a timezone."}

      not is_map(attributes) or not valid_json?(attributes, 16) or
          byte_size(Jason.encode!(attributes)) > @attribute_bytes ->
        {:error,
         "attributes must be a JSON object up to 16 KiB and 16 levels deep without NUL characters."}

      true ->
        {:ok,
         %{
           router_id: router.id,
           event_id: event_id,
           session_id: session_id,
           name: event["name"],
           occurred_at: occurred_at,
           inserted_at: now,
           span_id: event["span_id"],
           parent_span_id: event["parent_span_id"],
           cause_id: event["cause_id"],
           request_id: event["request_id"],
           attributes: attributes
         }}
    end
  end

  defp row(_, _, _, _), do: {:error, "Expected an event object."}

  defp timestamp(%DateTime{year: year} = dt) when year in 1..9999 do
    %{dt | microsecond: {elem(dt.microsecond, 0), 6}}
  end

  defp timestamp(value) when is_binary(value) and byte_size(value) <= 64 do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _} -> timestamp(dt)
      _ -> nil
    end
  end

  defp timestamp(_), do: nil

  defp valid_id?(s),
    do:
      is_binary(s) and byte_size(s) in 1..255 and String.valid?(s) and String.trim(s) != "" and
        not String.match?(s, ~r/[[:cntrl:]]/u)

  # PostgreSQL jsonb rejects NUL even if valid JSON escaped it.
  defp valid_json?(s, _) when is_binary(s), do: not String.contains?(s, <<0>>)

  defp valid_json?(m, depth) when is_map(m),
    do:
      depth > 0 and
        Enum.all?(m, fn {k, v} -> valid_json?(k, depth) and valid_json?(v, depth - 1) end)

  defp valid_json?(l, depth) when is_list(l),
    do: depth > 0 and Enum.all?(l, &valid_json?(&1, depth - 1))

  defp valid_json?(v, _), do: is_nil(v) or is_number(v) or is_boolean(v)

  defp insert(router, rows) do
    {count, inserted} =
      Repo.insert_all(Event, rows,
        on_conflict: :nothing,
        conflict_target: [:router_id, :session_id, :event_id],
        returning: [
          :id,
          :router_id,
          :session_id,
          :event_id,
          :name,
          :inserted_at,
          :span_id,
          :parent_span_id,
          :cause_id
        ],
        log: false
      )

    DodoRouter.Applications.Flow.publish_events(inserted)

    for %{session_id: session_id} <- Enum.uniq_by(inserted, & &1.session_id) do
      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        "router:#{router.id}:traces",
        {:trace_events, session_id}
      )
    end

    {:ok,
     %{
       accepted: count,
       duplicates: length(rows) - count,
       event_ids: Enum.map(rows, & &1.event_id)
     }}
  end
end
