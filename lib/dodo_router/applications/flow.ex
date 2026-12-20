defmodule DodoRouter.Applications.Flow do
  @moduledoc """
  Small metadata projections for the live viewer. Payloads, credentials and
  event attributes never enter the flow topics or the LiveView state.
  """
  import Ecto.Query
  alias DodoRouter.{Activity, Logs.RequestLog, Repo, Routers.Router, Traces.Event, Traces.Headers}

  @window 32
  @log_fields ~w(id router_id request_id session_id inserted_at status final_model final_provider latency_ms request_headers)a
  @event_fields ~w(id router_id event_id session_id name inserted_at span_id parent_span_id cause_id)a

  def topic(id), do: "flow:router:#{id}"
  def app_topic(id), do: "flow:application:#{id}"

  def visible?(log),
    do:
      Map.get(log, :traffic_type, "proxy") == "proxy" and is_nil(Map.get(log, :replayed_from_id)) and
        is_nil(Map.get(log, :idempotent_replay_of_id))

  def publish(log) do
    if visible?(log), do: send_row(request(log))
  end

  def publish_events(events), do: Enum.each(events, &send_row(observation(&1)))

  defp send_row(row),
    do: Phoenix.PubSub.broadcast(DodoRouter.PubSub, topic(row.router_id), {:flow, row})

  def finish(router_id, request_id) do
    Phoenix.PubSub.broadcast(
      DodoRouter.PubSub,
      topic(router_id),
      {:flow_end, router_id, request_id}
    )
  end

  defp request(log) do
    headers = Headers.read(Map.get(log, :request_headers))

    %{
      id: "call-" <> log.request_id,
      log_id: Map.get(log, :id),
      router_id: log.router_id,
      session: Map.get(log, :session_id),
      at: Map.get_lazy(log, :inserted_at, &DateTime.utc_now/0),
      status: Map.get(log, :status, "pending"),
      provider: Map.get(log, :final_provider),
      model: Map.get(log, :final_model) || "Unknown model",
      latency: Map.get(log, :latency_ms),
      refs: [log.request_id, headers["x-dodo-span-id"]],
      parent: headers["x-dodo-parent-span-id"],
      cause: headers["x-dodo-cause-id"]
    }
  end

  defp observation(e) do
    %{
      id: "event-" <> e.id,
      log_id: nil,
      router_id: e.router_id,
      session: e.session_id,
      at: e.inserted_at,
      status: "event",
      provider: "Application",
      model: e.name,
      latency: nil,
      refs: [e.event_id, e.span_id],
      parent: e.parent_span_id,
      cause: e.cause_id
    }
  end

  def snapshot(scope, ids, session) do
    routes = from r in Router, where: r.user_id == ^scope.user.id and r.id in ^ids, select: r.id

    logs =
      from l in RequestLog,
        where:
          l.router_id in subquery(routes) and l.traffic_type == "proxy" and
            is_nil(l.replayed_from_id) and is_nil(l.idempotent_replay_of_id),
        order_by: [desc: l.inserted_at, desc: l.id],
        limit: @window,
        select: map(l, ^@log_fields)

    events =
      from e in Event,
        where: e.router_id in subquery(routes),
        order_by: [desc: e.inserted_at, desc: e.id],
        limit: @window,
        select: map(e, ^@event_fields)

    calls = Enum.map(recent(logs, session), &request/1)
    observed = Enum.map(recent(events, session), &observation/1)
    history = Enum.sort_by(calls ++ observed, & &1.at, {:desc, DateTime}) |> Enum.take(@window)

    pending =
      Activity.list_pending(ids)
      |> Enum.filter(&visible?/1)
      |> Enum.map(&request/1)
      |> Enum.filter(&(is_nil(session) or &1.session == session))
      |> Map.new(&{&1.id, &1})
      |> Map.drop(Enum.map(history, & &1.id))

    %{history: history, pending: pending}
  end

  defp recent(query, nil), do: Repo.all(query)
  defp recent(query, session), do: Repo.all(from q in query, where: q.session_id == ^session)

  def put(state, %{status: "pending"} = row) do
    if Enum.any?(state.history, &(&1.id == row.id)),
      do: state,
      else: %{state | pending: Map.put(state.pending, row.id, row)}
  end

  def put(state, row) do
    history = [row | Enum.reject(state.history, &(&1.id == row.id))] |> Enum.take(@window)
    %{history: history, pending: Map.delete(state.pending, row.id)}
  end

  def feed(state) do
    rows =
      (Enum.sort_by(Map.values(state.pending), & &1.at, {:desc, DateTime}) ++ state.history)
      |> Enum.take(@window)

    index =
      for row <- rows,
          row.session not in [nil, ""],
          ref <- Enum.uniq(row.refs),
          ref not in [nil, ""],
          reduce: %{} do
        map -> Map.update(map, {row.session, ref}, [row], &[row | &1])
      end

    Enum.map(rows, fn row ->
      parent =
        Enum.find_value([row.parent, row.cause], fn ref ->
          case index[{row.session, ref}] do
            [origin] when origin.id != row.id -> origin
            _ -> nil
          end
        end)

      Map.merge(row, %{origin: parent && parent.router_id, origin_id: parent && parent.id})
    end)
  end

  # Follow actual references backward, never join two sessions by time or name.
  def handoff(rows) do
    by_id = Map.new(rows, &{&1.id, &1})

    case Enum.find(rows, & &1.origin_id) do
      nil -> []
      row -> ancestors(row, by_id, [])
    end
  end

  defp ancestors(nil, _, path), do: path

  defp ancestors(row, by_id, path) do
    if Enum.any?(path, &(&1.id == row.id)) do
      []
    else
      ancestors(by_id[row.origin_id], by_id, [row | path])
    end
  end
end
