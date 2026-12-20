defmodule DodoRouter.Applications.Investigation do
  @moduledoc """
  A pinned interval from a Monitoring incident. Reopen the exact affected
  requests even when later issues extend the cluster or push it off the list.
  """
  import Ecto.Query
  alias DodoRouter.{Applications, Logs.RequestLog, Repo}

  @page_size 20

  def params(incident) do
    %{
      router_id: incident.router_id,
      first: DateTime.to_iso8601(incident.first),
      last: DateTime.to_iso8601(incident.last)
    }
  end

  def fetch(scope, application_id, params, authorize \\ fn _ -> true end) do
    with %{"router_id" => id, "first" => start, "last" => finish}
         when is_binary(start) and is_binary(finish) <- params,
         {:ok, first, _} <- DateTime.from_iso8601(start),
         {:ok, last, _} <- DateTime.from_iso8601(finish),
         true <- DateTime.diff(last, first, :microsecond) in 0..86_400_000_000,
         page when is_integer(page) <- page(Map.get(params, "page", 1)),
         %{routers: routers} <- Applications.get(scope, application_id),
         %{} = route <- Enum.find(routers, &(&1.id == id)),
         true <- authorize.(route) do
      investigate(scope, route, first, last, page)
    else
      _ -> :error
    end
  end

  defp page(value) when is_binary(value) and byte_size(value) <= 9 do
    case Integer.parse(value) do
      {n, ""} -> page(n)
      _ -> :error
    end
  end

  defp page(n) when is_integer(n) and n in 1..999_999_999, do: n
  defp page(_), do: :error

  defp investigate(scope, route, first, last, page) do
    base =
      from l in RequestLog,
        join: r in assoc(l, :router),
        where:
          r.user_id == ^scope.user.id and l.router_id == ^route.id and l.traffic_type == "proxy" and
            l.inserted_at >= ^first and l.inserted_at <= ^last

    counts =
      Repo.one(
        from l in base,
          select: %{
            total: count(),
            failed: filter(count(), l.status == "error"),
            recovered: filter(count(), l.status == "fallback"),
            sessions: filter(count(l.session_id, :distinct), l.status in ["error", "fallback"])
          }
      )

    affected = counts.failed + counts.recovered
    offset = (page - 1) * @page_size

    if offset >= affected do
      :error
    else
      issues = issues(base)

      rows =
        Repo.all(
          from i in subquery(issues),
            order_by: [desc: i.at, desc: i.id],
            limit: @page_size,
            offset: ^offset
        )

      {:ok,
       Map.merge(counts, %{
         router_id: route.id,
         router: route.slug,
         route: route.name,
         first: first,
         last: last,
         reasons: reasons(issues),
         rows: Enum.map(rows, &display/1),
         page: page,
         more: offset + @page_size < affected
       })}
    end
  end

  # As in Monitoring, the first attempt caused the fallback. Its HTTP
  # status can be absent. Never treat the replacement's 200 as the cause.
  defp issues(base) do
    from l in base,
      where: l.status in ["error", "fallback"],
      select: %{
        id: l.id,
        session_id: l.session_id,
        title: l.session_name,
        status: l.status,
        latency_ms: l.latency_ms,
        at: l.inserted_at,
        provider:
          fragment(
            "coalesce(?->0->>'provider', case when ? = 'error' then ? end)",
            l.attempted_steps,
            l.status,
            l.final_provider
          ),
        model:
          fragment(
            "coalesce(?->0->>'model', case when ? = 'error' then ? end)",
            l.attempted_steps,
            l.status,
            l.final_model
          ),
        served_provider: l.final_provider,
        served_model: l.final_model,
        code:
          fragment(
            "coalesce(?->0->>'http_status', case when ? = 'error' then ?::text end)",
            l.attempted_steps,
            l.status,
            l.http_status
          )
      }
  end

  defp reasons(issues) do
    Repo.all(from i in subquery(issues), group_by: i.code, select: {i.code, count()})
    |> Enum.reduce(%{}, fn {code, n}, acc -> Map.update(acc, label(code), n, &(&1 + n)) end)
    |> Enum.map(fn {label, count} -> %{label: label, count: count} end)
    |> Enum.sort_by(&{-&1.count, &1.label})
  end

  defp display(row) do
    row
    |> Map.delete(:code)
    |> Map.put(:reason, label(row.code))
    |> Map.put(:title, row.title || row.session_id || "Unlinked request")
  end

  defp label("429"), do: "Rate limited"
  defp label(code) when code in ["401", "403"], do: "Access denied"
  defp label(code) when code in ["408", "504"], do: "Timeout"

  defp label(<<digit, a, b>> = code) when digit in ?4..?5 and a in ?0..?9 and b in ?0..?9,
    do: "HTTP #{code}"

  defp label(_), do: "Unknown cause"
end
