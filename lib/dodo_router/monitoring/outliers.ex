defmodule DodoRouter.Monitoring.Outliers do
  @moduledoc "On-demand comparison of priced calls and session totals within a single router and period."
  import Ecto.Query
  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Repo
  alias DodoRouter.Routers.Router

  def inspect_window(%Scope{} = scope, router, since, until, basis) do
    amount = if basis == "list", do: :list_cost_usd, else: :estimated_cost_usd

    base =
      from(l in RequestLog,
        join: r in Router,
        on: l.router_id == r.id,
        where:
          r.user_id == ^scope.user.id and l.router_id == ^router.id and l.traffic_type == "proxy" and
            l.inserted_at >= ^since and l.inserted_at < ^until
      )

    calls =
      from(l in base,
        where:
          not is_nil(l.final_model) and not is_nil(l.final_provider) and
            not is_nil(field(l, ^amount)),
        select: %{
          id: l.id,
          provider: l.final_provider,
          model: l.final_model,
          cost: field(l, ^amount)
        }
      )

    sessions =
      from(l in base,
        where: not is_nil(l.session_id) and l.session_id != "",
        group_by: l.session_id,
        having: count(field(l, ^amount)) == count(),
        select: %{
          id: l.session_id,
          provider: fragment("''::text"),
          model: fragment("''::text"),
          cost: sum(field(l, ^amount))
        }
      )

    %{calls: unusual(calls), sessions: unusual(sessions), until: until}
  end

  defp unusual(rows) do
    benchmarks =
      from(i in subquery(rows),
        group_by: [i.provider, i.model],
        having: count() >= 20,
        select: %{
          provider: i.provider,
          model: i.model,
          n: count(),
          median:
            type(
              fragment("(percentile_cont(0.5) WITHIN GROUP (ORDER BY ?))::numeric", i.cost),
              :decimal
            )
        }
      )

    from(i in subquery(rows),
      join: b in subquery(benchmarks),
      on: i.model == b.model and i.provider == b.provider,
      where: b.median > 0 and i.cost >= 3 * b.median,
      order_by: [desc: i.cost, asc: i.id],
      limit: 3,
      select: %{
        id: i.id,
        model: i.model,
        provider: i.provider,
        cost: i.cost,
        median: b.median,
        n: b.n
      }
    )
    |> Repo.all()
  end
end
