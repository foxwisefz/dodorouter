defmodule DodoRouter.Applications.Signals do
  @moduledoc """
  Descriptive signals from adjacent days of proxy traffic. Floors limit noise
  from sparse samples and small absolute changes. These are prompts to
  investigate, not conclusions about a provider or a routing decision.
  """
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo}

  @metrics [
    {"failure", 100, "Why are more requests failing?",
     "Check whether failures cluster on one model or connection before changing routing."},
    {"fallback", 90, "Why are more requests using a fallback?",
     "Inspect the first failed step. Check connection health before testing a different primary."},
    {"latency", 80, "Why is the first byte taking longer?",
     "Compare similar prompts and model settings. Test a faster option only if quality holds up."},
    {"cost", 70, "Why has the list cost per request risen?",
     "Compare token counts and model prices. Test a cheaper option on the same examples before switching."}
  ]

  def detect(%Scope{}, []), do: []

  def detect(%Scope{user: user}, ids) do
    now = DateTime.utc_now()
    cutoff = DateTime.add(now, -24, :hour)
    start = DateTime.add(cutoff, -24, :hour)

    window = %{
      "from" => DateTime.to_iso8601(cutoff),
      "to" => DateTime.to_iso8601(now),
      "previous_from" => DateTime.to_iso8601(start)
    }

    samples =
      from l in RequestLog,
        join: r in assoc(l, :router),
        where:
          r.user_id == ^user.id and l.router_id in ^ids and l.traffic_type == "proxy" and
            l.inserted_at >= ^start and l.inserted_at < ^now,
        select: %{
          router_id: l.router_id,
          slug: r.slug,
          recent: l.inserted_at >= ^cutoff,
          status: l.status,
          ttfb: l.ttfb_ms,
          cost: l.list_cost_usd
        }

    totals =
      Repo.all(
        from s in subquery(samples),
          group_by: [s.router_id, s.slug, s.recent],
          having: count() >= 20,
          select: %{
            router_id: s.router_id,
            slug: s.slug,
            recent: s.recent,
            requests: count(),
            failed: filter(count(), s.status == "error"),
            fallback: filter(count(), s.status == "fallback"),
            timed: filter(count(), s.status in ["success", "fallback"] and s.ttfb >= 0),
            wait:
              fragment(
                "percentile_cont(0.5) WITHIN GROUP (ORDER BY ?) FILTER (WHERE ? IN ('success','fallback') AND ? >= 0)",
                s.ttfb,
                s.status,
                s.ttfb
              ),
            priced: count(s.cost),
            cost: fragment("avg(?)::float8", s.cost)
          }
      )

    previous = for t <- totals, not t.recent, into: %{}, do: {t.router_id, t}

    signals =
      for row <- totals,
          row.recent,
          prior = previous[row.router_id],
          {kind, priority, title, decision} <- @metrics,
          current = measure(kind, row),
          old = measure(kind, prior),
          regression?(kind, current, old) do
        %{
          "router_id" => row.router_id,
          "router" => row.slug,
          "kind" => kind,
          "priority" => priority,
          "title" => title,
          "decision" => decision,
          "reason" => reason(kind, current, old),
          "evidence" =>
            Map.merge(window, %{"current" => current, "previous" => old, "unit" => unit(kind)})
        }
      end

    Enum.sort_by(
      signals,
      &{-&1["priority"], -&1["evidence"]["current"]["observed"], &1["router_id"]}
    )
  end

  defp unit("latency"), do: "ms"
  defp unit("cost"), do: "usd"
  defp unit(_), do: "percent"

  defp measure("latency", t), do: sample(t.wait, t.timed, t.requests - t.failed)
  defp measure("cost", t), do: sample(t.cost, t.priced, t.requests)

  defp measure(kind, t) do
    count = if kind == "failure", do: t.failed, else: t.fallback
    sample(100 * count / t.requests, count, t.requests)
  end

  defp sample(value, n, total), do: %{"value" => value, "observed" => n, "total" => total}

  defp regression?(kind, a, b) when kind in ["failure", "fallback"] do
    a["observed"] >= 5 and
      20 * (a["observed"] * b["total"] - b["observed"] * a["total"]) >= a["total"] * b["total"]
  end

  defp regression?(kind, a, b) do
    floor = if kind == "latency", do: 200, else: 0.001

    Enum.all?([a, b], &(&1["observed"] >= 20 and 5 * &1["observed"] >= 4 * &1["total"])) and
      a["value"] >= max(b["value"] * 1.3, b["value"] + floor)
  end

  defp reason(kind, a, b) when kind in ["failure", "fallback"] do
    verb = if kind == "failure", do: "failed", else: "used a fallback"

    "#{a["observed"]} of #{a["total"]} requests #{verb} in the last 24 hours (#{pct(a)}), up from #{b["observed"]} of #{b["total"]} (#{pct(b)}) the day before."
  end

  defp reason("latency", a, b) do
    "Median time to first byte rose from #{round(b["value"])} ms (#{coverage(b)} responses timed) to #{round(a["value"])} ms (#{coverage(a)} timed) in the last 24 hours versus the previous day."
  end

  defp reason("cost", a, b) do
    "Mean list cost per request rose from #{price(b)} (#{coverage(b)} priced) to #{price(a)} (#{coverage(a)} priced) in the last 24 hours versus the previous day."
  end

  defp coverage(s), do: "#{s["observed"]} of #{s["total"]}"
  defp price(s), do: "$" <> :erlang.float_to_binary(s["value"], decimals: 4)
  defp pct(s), do: "#{Float.round(s["value"], 1)}%"
end
