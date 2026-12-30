defmodule DodoRouter.Traces.Conversations do
  @moduledoc "Conversation identity is the exact session ID within one owner's visible routers."
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo, Routers.Router, Traces.Event}
  import Ecto.Query

  @filters ~w(all multiple_routers errors interruptions playback)
  def filters, do: @filters

  def list(%Scope{user: user}, ids, term, limit, offset, view \\ "all", route_id \\ nil) do
    requests =
      from l in RequestLog,
        where: l.router_id in ^ids and not is_nil(l.session_id),
        group_by: [l.router_id, l.session_id],
        select: %{
          router_id: l.router_id,
          session_id: l.session_id,
          at: max(l.inserted_at),
          name: max(l.session_name),
          requests: count(l.id),
          events: 0,
          start:
            min(
              type(
                fragment(
                  "(? - greatest(?, 0) * interval '1 millisecond')",
                  l.inserted_at,
                  l.latency_ms
                ),
                :utc_datetime_usec
              )
            ),
          errors: filter(count(l.id), l.status == "error"),
          voice: filter(count(l.id), l.call_type in ["realtime", "speech"]),
          priced: count(l.estimated_cost_usd),
          cost: sum(l.estimated_cost_usd),
          interruptions: 0,
          playback: 0
        }

    app =
      from e in Event,
        where: e.router_id in ^ids,
        group_by: [e.router_id, e.session_id],
        select: %{
          router_id: e.router_id,
          session_id: e.session_id,
          at: max(e.occurred_at),
          name: type(^nil, :string),
          requests: 0,
          events: count(e.id),
          start: min(e.occurred_at),
          errors: 0,
          voice: 0,
          priced: 0,
          cost: type(^nil, :decimal),
          interruptions:
            filter(
              count(e.id),
              e.name in ["playback.interrupted", "playback.discarded", "tool_call_cancellation"] or
                like(e.name, "%.cancelled") or like(e.name, "%.canceled") or
                like(e.name, "%.interrupted")
            ),
          playback: filter(count(e.id), e.name == "playback.started")
        }

    combined = union_all(requests, ^app)
    search = "%" <> String.replace(term, ["\\", "%", "_"], &("\\" <> &1)) <> "%"

    from(c in subquery(combined),
      join: r in Router,
      on: c.router_id == r.id,
      where: r.user_id == ^user.id,
      group_by: c.session_id,
      having:
        ilike(c.session_id, ^search) or
          fragment(
            "bool_or(? ILIKE ? OR ? ILIKE ? OR ? ILIKE ?)",
            c.name,
            ^search,
            r.slug,
            ^search,
            r.name,
            ^search
          ),
      order_by: [desc: max(c.at), asc: c.session_id],
      limit: ^limit,
      offset: ^offset,
      select: %{
        session_id: c.session_id,
        name: max(c.name),
        last_activity: max(c.at),
        routers: fragment("array_agg(DISTINCT ? ORDER BY ?)", r.slug, r.slug),
        requests: fragment("sum(?)::bigint", c.requests),
        application_events: fragment("sum(?)::bigint", c.events),
        started_at: type(min(c.start), :utc_datetime_usec),
        errors: fragment("sum(?)::bigint", c.errors),
        voice_requests: fragment("sum(?)::bigint", c.voice),
        interruptions: fragment("sum(?)::bigint", c.interruptions),
        playback_starts: fragment("sum(?)::bigint", c.playback),
        unpriced_requests: fragment("sum(? - ?)::bigint", c.requests, c.priced),
        cost_usd: type(sum(c.cost), :float)
      }
    )
    |> filter_view(view)
    |> involving(route_id)
    |> Repo.all()
  end

  # Reduce the visible page to at most 24 bins per conversation in Postgres.
  # Per-row scales preserve gaps in both short voice calls and long jobs.
  def activity(%Scope{user: user}, sessions, ids \\ :all) do
    routers = from r in Router, where: r.user_id == ^user.id, select: r.id

    routers = if ids == :all, do: routers, else: from(r in routers, where: r.id in ^ids)

    calls =
      from l in RequestLog,
        where: l.router_id in subquery(routers) and l.session_id in ^sessions,
        select: %{session_id: l.session_id, at: l.inserted_at, failed: l.status == "error"}

    events =
      from e in Event,
        where: e.router_id in subquery(routers) and e.session_id in ^sessions,
        select: %{session_id: e.session_id, at: e.occurred_at, failed: false}

    activity = union_all(calls, ^events)

    buckets =
      from a in subquery(activity),
        windows: [session: [partition_by: a.session_id]],
        select: %{
          session_id: a.session_id,
          failed: a.failed,
          bucket:
            fragment(
              "least(23, floor(24 * extract(epoch from (? - ?)) / greatest(0.000001, extract(epoch from (? - ?)))))::integer",
              a.at,
              over(min(a.at), :session),
              over(max(a.at), :session),
              over(min(a.at), :session)
            )
        }

    from(b in subquery(buckets),
      group_by: [b.session_id, b.bucket],
      select: {b.session_id, b.bucket, count(), fragment("bool_or(?)", b.failed)}
    )
    |> Repo.all()
    |> Enum.group_by(&elem(&1, 0))
    |> Map.new(fn {id, bins} ->
      peak = bins |> Enum.map(&elem(&1, 2)) |> Enum.max()

      points =
        Map.new(bins, fn {_, index, n, failed} ->
          {index, {round(4 + 16 * :math.sqrt(n / peak)), failed}}
        end)

      {id, for(i <- 0..23, do: Map.get(points, i, {2, false}))}
    end)
  end

  # Select matching sessions after grouping, so a voice route keeps the
  # writer, tools and narration in the same conversation and cost total.
  defp involving(query, nil), do: query

  defp involving(query, id),
    do: having(query, [c], filter(count(c.router_id), c.router_id == ^id) > 0)

  defp filter_view(q, {:sessions, ids}), do: where(q, [c], c.session_id in ^ids)
  defp filter_view(q, "all"), do: q
  defp filter_view(q, "multiple_routers"), do: having(q, [c], count(c.router_id, :distinct) > 1)
  defp filter_view(q, "errors"), do: having(q, [c], sum(c.errors) > 0)
  defp filter_view(q, "interruptions"), do: having(q, [c], sum(c.interruptions) > 0)
  defp filter_view(q, "playback"), do: having(q, [c], sum(c.playback) > 0)
end
