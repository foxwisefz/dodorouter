defmodule DodoRouter.Routers.Impact do
  @moduledoc """
  Matched, descriptive traffic windows around a saved routing change.
  The clock is the request log's insertion time, not a routing-version tag.
  """
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo}
  alias DodoRouter.Routers.RoutingVersion

  @day_ms 86_400_000

  def fetch(%Scope{} = scope, version_id) do
    case RoutingVersion.get(scope, version_id) do
      %RoutingVersion{} = version ->
        change = version.inserted_at
        now = DateTime.utc_now()
        {previous, following} = neighbors(version)
        elapsed = DateTime.diff(now, change, :millisecond)

        ms =
          Enum.min([
            @day_ms,
            elapsed,
            if(previous, do: DateTime.diff(change, previous, :millisecond), else: @day_ms),
            if(following, do: DateTime.diff(following, change, :millisecond), else: @day_ms)
          ])
          |> max(0)

        before = window(version.router_id, DateTime.add(change, -ms, :millisecond), change)
        later = window(version.router_id, change, DateTime.add(change, ms, :millisecond))
        status = status(scope, version, following)

        {:ok,
         %{
           version_id: version.id,
           router_id: version.router_id,
           changed_at: DateTime.to_iso8601(change),
           status: status,
           window_ms: ms,
           before: before,
           after: later,
           notes: notes(before, later, status, following)
         }}

      nil ->
        :error
    end
  end

  # Equal timestamps on distinct versions leave no isolatable window.
  defp neighbors(v) do
    Repo.one(
      from other in RoutingVersion,
        where: other.router_id == ^v.router_id and other.id != ^v.id,
        select:
          {filter(max(other.inserted_at), other.inserted_at <= ^v.inserted_at),
           filter(min(other.inserted_at), other.inserted_at >= ^v.inserted_at)}
    )
  end

  defp status(scope, v, following) do
    snapshot = RoutingVersion.after_snapshot(v)

    cond do
      is_nil(snapshot) or following == v.inserted_at -> "unverified"
      not is_nil(following) -> "superseded"
      snapshot == RoutingVersion.live(scope, v.router_id) -> "live"
      true -> "superseded"
    end
  end

  defp window(router_id, start, stop) do
    metrics =
      Repo.one(
        from l in RequestLog,
          where:
            l.router_id == ^router_id and l.traffic_type == "proxy" and l.inserted_at >= ^start and
              l.inserted_at < ^stop,
          select: %{
            requests: count(),
            failed: filter(count(), l.status == "error"),
            recovered: filter(count(), l.status == "fallback"),
            timed: filter(count(), l.status in ["success", "fallback"] and l.ttfb_ms >= 0),
            median_wait_ms:
              fragment(
                "percentile_cont(0.5) WITHIN GROUP (ORDER BY ?) FILTER (WHERE ? IN ('success','fallback') AND ? >= 0)",
                l.ttfb_ms,
                l.status,
                l.ttfb_ms
              ),
            priced: count(l.list_cost_usd),
            mean_list_cost_usd: fragment("avg(?)::float8", l.list_cost_usd),
            missing_latency: filter(count(), is_nil(l.latency_ms) or l.latency_ms < 0),
            crossing:
              filter(
                count(),
                fragment("? - ? * interval '1 millisecond'", l.inserted_at, l.latency_ms) <
                  type(^start, :utc_datetime_usec)
              )
          }
      )

    Map.merge(metrics, %{from: DateTime.to_iso8601(start), to: DateTime.to_iso8601(stop)})
  end

  defp notes(before, later, status, following) do
    [
      "Proxy requests are grouped by log time. Equal windows stop at 24 hours or the nearest recorded change. Traffic mix can shift, so differences do not establish cause.",
      "First byte covers timed, successful responses including fallbacks. Mean list cost covers priced requests only.",
      if(status == "unverified",
        do: "The routing history cannot confirm which settings were live after this change."
      ),
      if(status == "superseded" and is_nil(following),
        do: "Live settings differ from this change. The time of the next edit is unknown."
      ),
      if(before.requests == 0 or later.requests == 0,
        do: "Both windows need traffic before they can be compared."
      ),
      if(before.crossing + later.crossing + before.missing_latency + later.missing_latency > 0,
        do:
          "Some requests may have started before their window. Logged durations only approximate start times."
      )
    ]
    |> Enum.reject(&is_nil/1)
  end
end
