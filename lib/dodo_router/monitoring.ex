defmodule DodoRouter.Monitoring do
  @moduledoc """
  Comparative dashboard metrics. All cohorts are completed proxy calls from
  owned routers, with one shared half-open cutoff for both periods.
  """
  import Ecto.Query

  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Repo
  alias DodoRouter.Routers.Router

  @empty %{
    total_requests: 0,
    successful_requests: 0,
    error_requests: 0,
    fallback_requests: 0,
    measured: 0,
    p50: nil,
    p95: nil,
    total_cost_usd: nil,
    total_list_cost_usd: nil,
    total_tokens: 0,
    prompt_tokens: 0,
    completion_tokens: 0,
    priced: 0,
    listed: 0,
    cache_read_tokens: nil,
    cache_write_tokens: nil
  }

  def snapshot(%Scope{} = scope, routers, hours, opts \\ []) do
    now = DateTime.utc_now()
    start = DateTime.add(now, -hours, :hour)
    earlier = DateTime.add(start, -hours, :hour)
    owned = Enum.filter(routers, &(&1.user_id == scope.user.id))
    ids = Enum.map(owned, & &1.id)
    names = Map.new(owned, &{&1.id, &1.name})

    base =
      from(l in RequestLog,
        join: r in Router,
        on: l.router_id == r.id,
        where:
          r.user_id == ^scope.user.id and l.router_id in ^ids and l.traffic_type == "proxy" and
            l.inserted_at < ^now
      )

    periods = from(l in base, where: l.inserted_at >= ^earlier)
    stats = period_stats(periods, start)
    # A completion in the last quarter hour rules out silence without
    # reading any earlier days. Check only routers that could qualify.
    cutoff = DateTime.add(now, -15, :minute)

    candidates =
      Enum.reject(ids, fn id ->
        case stats[{id, true}] do
          %{latest: at} -> DateTime.compare(at, cutoff) != :lt
          nil -> false
        end
      end)

    quiet =
      if candidates == [],
        do: %{},
        else: typical_counts(where(base, [l], l.router_id in ^candidates), now)

    rows =
      for id <- ids do
        current = Map.get(stats, {id, true}, @empty)
        prior = Map.get(stats, {id, false}, @empty)
        typical = quiet[id]
        health = health(current, prior, typical)

        %{
          id: id,
          name: names[id],
          current: current,
          prior: prior,
          typical: typical,
          health: health
        }
      end

    ordered =
      Enum.sort_by(rows, fn row ->
        {rank(row.health), -row.current.error_requests, String.downcase(row.name), row.id}
      end)

    incidents =
      if Enum.any?(rows, &(&1.current.error_requests + &1.current.fallback_requests > 0)),
        do: incidents(base, start, now, names),
        else: []

    models =
      if opts[:include_models] && Enum.any?(rows, &(&1.current.total_requests > 0)),
        do: DodoRouter.Monitoring.Spend.models(periods, start),
        else: []

    snapshot = %{rows: ordered, incidents: incidents, models: models, since: start, until: now}
    if opts[:hourly], do: Map.put(snapshot, :hours, hourly(base, start, hours)), else: snapshot
  end

  defp hourly(base, start, hours) do
    counts =
      from(l in base,
        where: l.inserted_at >= ^start,
        group_by: selected_as(:slot),
        select: %{
          slot:
            selected_as(
              fragment(
                "floor(extract(epoch from (? - ?::timestamp)) / 3600)::integer",
                l.inserted_at,
                type(^start, :utc_datetime_usec)
              ),
              :slot
            ),
          total: count(),
          failed: filter(count(), l.status == "error"),
          recovered: filter(count(), l.status == "fallback")
        }
      )
      |> Repo.all()
      |> Map.new(&{&1.slot, &1})

    for index <- 0..(hours - 1) do
      from = DateTime.add(start, index, :hour)

      Map.merge(Map.get(counts, index, %{total: 0, failed: 0, recovered: 0}), %{
        from: from,
        to: DateTime.add(from, 1, :hour)
      })
    end
  end

  defp period_stats(periods, start) do
    from(l in periods,
      group_by: [l.router_id, selected_as(:current)],
      select: %{
        id: l.router_id,
        current: selected_as(l.inserted_at >= ^start, :current),
        earliest: min(l.inserted_at),
        latest: max(l.inserted_at),
        total_requests: count(),
        successful_requests: filter(count(), l.status in ["success", "fallback"]),
        error_requests: filter(count(), l.status == "error"),
        fallback_requests: filter(count(), l.status == "fallback"),
        measured: count(l.latency_ms),
        p50: fragment("percentile_cont(0.5) WITHIN GROUP (ORDER BY ?)", l.latency_ms),
        p95: fragment("percentile_cont(0.95) WITHIN GROUP (ORDER BY ?)", l.latency_ms),
        total_cost_usd: sum(l.estimated_cost_usd),
        priced: count(l.estimated_cost_usd),
        total_list_cost_usd: sum(l.list_cost_usd),
        total_tokens: sum(l.total_tokens),
        prompt_tokens: sum(l.prompt_tokens),
        completion_tokens: sum(l.completion_tokens),
        listed: count(l.list_cost_usd),
        cache_read_tokens: filter(sum(l.cache_read_tokens), not is_nil(l.prompt_tokens)),
        cache_write_tokens: filter(sum(l.cache_write_tokens), not is_nil(l.prompt_tokens))
      }
    )
    |> Repo.all()
    |> Map.new(&{{&1.id, &1.current}, &1})
  end

  # Compare to exactly these 15 minutes UTC on each of the preceding seven
  # days. Keep the indexed timestamp bare in each range predicate.
  defp typical_counts(base, now) do
    intervals =
      Enum.reduce(0..7, dynamic(false), fn day, acc ->
        stop = DateTime.add(now, -day, :day)
        start = DateTime.add(stop, -15, :minute)
        dynamic([l], ^acc or (l.inserted_at >= ^start and l.inserted_at < ^stop))
      end)

    from(l in base,
      where: ^intervals,
      group_by: [l.router_id, selected_as(:slot)],
      select: %{
        id: l.router_id,
        slot:
          selected_as(
            fragment(
              "floor(extract(epoch from (?::timestamp - ?)) / 86400)::integer",
              ^now,
              l.inserted_at
            ),
            :slot
          ),
        total: count()
      }
    )
    |> Repo.all()
    |> Enum.group_by(& &1.id)
    |> Map.new(fn {id, rows} ->
      counts = Enum.map(rows, & &1.total)
      enough = length(rows) == 7 and Enum.all?(rows, &(&1.slot > 0 and &1.total >= 10))
      {id, if(enough, do: Enum.min_max(counts))}
    end)
  end

  defp health(_, _, {_min, _max}), do: :quiet
  defp health(%{total_requests: 0}, _, _), do: :idle
  defp health(%{error_requests: n}, _, _) when n > 0, do: :failed

  defp health(%{measured: n, p95: ms}, %{measured: m, p95: baseline}, _)
       when n >= 20 and m >= 20 and ms >= baseline * 1.3 and ms - baseline >= 200, do: :slow

  defp health(%{fallback_requests: n}, _, _) when n > 0, do: :recovered
  defp health(_, _, _), do: :delivered

  defp rank(kind),
    do: Enum.find_index([:failed, :quiet, :slow, :recovered, :delivered, :idle], &(&1 == kind))

  # Use the first failing attempt, not the serving provider on a recovery.
  # A gap of more than 10 minutes without another issue ends the cluster.
  defp incidents(base, start, now, names) do
    issues =
      from(l in base,
        where: l.inserted_at >= ^start and l.status in ["error", "fallback"],
        windows: [timeline: [partition_by: l.router_id, order_by: [l.inserted_at, l.id]]],
        select: %{
          id: l.id,
          router_id: l.router_id,
          at: l.inserted_at,
          status: l.status,
          previous: over(lag(l.inserted_at), :timeline),
          provider:
            fragment(
              "coalesce(?->0->>'provider', case when ? = 'error' then ? end, 'Unknown')",
              l.attempted_steps,
              l.status,
              l.final_provider
            ),
          code:
            fragment(
              "coalesce(?->0->>'http_status', case when ? = 'error' and ? >= 400 then ?::text end, '')",
              l.attempted_steps,
              l.status,
              l.http_status,
              l.http_status
            )
        }
      )

    numbered =
      from(i in subquery(issues),
        windows: [timeline: [partition_by: i.router_id, order_by: [i.at, i.id]]],
        select: %{
          router_id: i.router_id,
          at: i.at,
          status: i.status,
          provider: i.provider,
          code: i.code,
          episode:
            over(
              count()
              |> filter(is_nil(i.previous) or i.at > datetime_add(i.previous, 10, "minute")),
              :timeline
            )
        }
      )

    episodes =
      from(i in subquery(numbered),
        group_by: [i.router_id, i.episode],
        order_by: [desc: max(i.at), asc: i.router_id],
        limit: 8,
        select: %{
          router_id: i.router_id,
          first: min(i.at),
          last: max(i.at),
          affected: count(),
          recovered: filter(count(), i.status == "fallback"),
          providers: count(i.provider, :distinct),
          provider: min(i.provider),
          codes: count(i.code, :distinct),
          code: min(i.code)
        }
      )

    # Read the full denominator only for the eight selected intervals.
    impact =
      from(l in RequestLog,
        where:
          l.router_id == parent_as(:episode).router_id and l.traffic_type == "proxy" and
            l.inserted_at >= parent_as(:episode).first and
            l.inserted_at <= parent_as(:episode).last,
        select: %{
          requests: count(),
          p95: fragment("percentile_cont(0.95) WITHIN GROUP (ORDER BY ?)", l.latency_ms),
          cost: sum(l.estimated_cost_usd),
          priced: count(l.estimated_cost_usd)
        }
      )

    from(e in subquery(episodes),
      as: :episode,
      inner_lateral_join: impact in subquery(impact),
      on: true,
      order_by: [desc: e.last, asc: e.router_id],
      select: {e, impact}
    )
    |> Repo.all()
    |> Enum.map(fn {row, impact} ->
      Map.merge(row, %{
        name: names[row.router_id],
        recent: DateTime.diff(now, row.last) < 600,
        impact: impact
      })
    end)
  end

  def drivers(rows, basis) do
    {amount, priced} =
      if basis == "list", do: {:list_cost_usd, :listed}, else: {:cost_usd, :priced}

    cond do
      Enum.all?(rows, & &1.current) ->
        :no_history

      Enum.any?(rows, &(&1[priced] < &1.total_requests)) ->
        :incomplete

      true ->
        rows
        |> Enum.group_by(&{&1.provider, &1.model})
        |> Enum.map(fn {{provider, model}, group} ->
          empty = %{amount => Decimal.new(0), total_requests: 0, total_tokens: 0}
          current = Enum.find(group, empty, & &1.current)
          prior = Enum.find(group, empty, &(!&1.current))

          %{
            model: model,
            provider: provider,
            delta: Decimal.sub(current[amount], prior[amount]),
            tokens: current.total_tokens,
            previous_tokens: prior.total_tokens,
            count: current.total_requests,
            previous: prior.total_requests
          }
        end)
        |> Enum.reject(&Decimal.equal?(&1.delta, 0))
        |> Enum.sort_by(&Decimal.abs(&1.delta), {:desc, Decimal})
        |> Enum.take(3)
    end
  end
end
