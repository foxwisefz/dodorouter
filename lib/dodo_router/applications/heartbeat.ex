defmodule DodoRouter.Applications.Heartbeat do
  @moduledoc "Production voice sockets, active work and minute buckets for the application directory."
  import Ecto.Query

  alias DodoRouter.{
    Activity,
    Applications.ClientApp,
    Applications.Flow,
    Logs.RequestLog,
    Repo,
    Routers.Router
  }

  def routes(scope, app_ids) do
    Repo.all(
      from a in ClientApp,
        join: r in assoc(a, :routers),
        where: a.id in ^app_ids and a.user_id == ^scope.user.id and r.user_id == ^scope.user.id,
        select: {a.id, r.id, r.name}
    )
    |> Enum.group_by(&elem(&1, 0), &{elem(&1, 1), elem(&1, 2)})
  end

  def recent(scope, ids) do
    since = DateTime.add(DateTime.utc_now(), -30, :minute)

    Repo.all(
      from l in RequestLog,
        join: r in Router,
        on: r.id == l.router_id,
        where:
          r.user_id == ^scope.user.id and l.router_id in ^ids and l.inserted_at >= ^since and
            l.traffic_type == "proxy" and is_nil(l.replayed_from_id) and
            is_nil(l.idempotent_replay_of_id),
        group_by: [l.router_id, fragment("date_trunc('minute', ?)", l.inserted_at), l.final_model],
        select: %{
          router_id: l.router_id,
          at: max(l.inserted_at),
          model: l.final_model,
          count: count(),
          errors: filter(count(), l.status == "error")
        }
    )
  end

  def record(history, row) do
    minute = div(DateTime.to_unix(row.at), 60)

    {same, rest} =
      Enum.split_with(
        history,
        &(&1.router_id == row.router_id and &1.model == row.model and
            div(DateTime.to_unix(&1.at), 60) == minute)
      )

    [
      %{
        router_id: row.router_id,
        model: row.model,
        at: row.at,
        count: 1 + Enum.sum_by(same, & &1.count),
        errors: Enum.sum_by(same, & &1.errors) + if(row.status == "error", do: 1, else: 0)
      }
      | rest
    ]
  end

  def current(ids) do
    %{
      voice: Activity.connected_voice(ids),
      pending:
        Activity.list_pending(ids)
        |> Enum.filter(&Flow.visible?/1)
        |> Enum.map(
          &Map.take(&1, [:router_id, :session_id, :request_id, :final_provider, :final_model])
        )
    }
  end

  def sessions(rows), do: Enum.uniq_by(rows, & &1.session_id)

  def card(app, routes, current, history) do
    names = Map.new(routes)
    visible = &Map.has_key?(names, &1.router_id)
    voice = current.voice |> Enum.filter(visible) |> sessions()
    pending = Enum.filter(current.pending, visible)
    minute = div(System.system_time(:second), 60)

    buckets =
      history
      |> Enum.filter(visible)
      |> Enum.group_by(&(minute - div(DateTime.to_unix(&1.at), 60)))

    bars =
      for offset <- 29..0//-1 do
        rows = Map.get(buckets, offset, [])
        %{count: Enum.sum_by(rows, & &1.count), errors: Enum.sum_by(rows, & &1.errors)}
      end

    latest = history |> Enum.filter(visible) |> Enum.max_by(& &1.at, DateTime, fn -> nil end)

    Map.merge(app, %{
      names: names,
      voice: voice,
      pending: pending,
      latest: latest,
      bars: bars,
      peak: max(1, Enum.max_by(bars, & &1.count).count),
      count: Enum.sum_by(bars, & &1.count),
      errors: Enum.sum_by(bars, & &1.errors)
    })
  end
end
