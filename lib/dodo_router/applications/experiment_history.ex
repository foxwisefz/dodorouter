defmodule DodoRouter.Applications.ExperimentHistory do
  @moduledoc "Paginate all three kinds of experiment together without copying saved results."
  import Ecto.Query
  alias DodoRouter.{Logs.Evaluation, Logs.RequestLog, Pipelines, Repo, Traces.Experiment}

  # Count complete scenarios instead of individual samples. A preference is
  # written to every run in a single transaction, including a tied vote.
  defp progress(scope, ids) do
    scenarios =
      from e in Pipelines.owned(scope, ids),
        join: r in Pipelines.Run,
        on: r.experiment_id == e.id,
        where:
          e.status in ["completed", "failed"] and
            fragment("cardinality(?) > 0", e.source_router_ids),
        group_by: [e.id, e.inserted_at, r.scenario],
        select: %{
          id: e.id,
          at: e.inserted_at,
          ready:
            count() >= 2 and
              count() ==
                filter(
                  count(),
                  r.status == "completed" and
                    (not is_nil(r.wav) or
                       fragment(
                         "(?[cardinality(?)] ->> 'output') ~ '[^[:space:]]'",
                         r.stages,
                         r.stages
                       ))
                ),
          voted:
            fragment("bool_and(to_jsonb(?) @> '[{\"source\":\"preference\"}]'::jsonb)", r.ratings)
        }

    from s in subquery(scenarios),
      group_by: [s.id, s.at],
      select: %{
        id: s.id,
        at: s.at,
        total: count(),
        ready: filter(count(), s.ready),
        reviewed: filter(count(), s.ready and s.voted)
      }
  end

  def pending(scope, ids) do
    from(p in subquery(progress(scope, ids)),
      where: p.ready > p.reviewed,
      order_by: [desc: p.at, desc: p.id],
      limit: 3
    )
    |> Repo.all()
  end

  def list(scope, ids, offset, limit) do
    comparisons =
      from e in Pipelines.owned(scope, ids),
        select: %{
          id: e.id,
          name: e.name,
          inserted_at: e.inserted_at,
          state: e.status,
          kind: type(^"comparison", :string)
        }

    replays = Experiment.visible(scope, ids) |> exclude(:order_by)

    replays =
      from e in replays,
        select: %{
          id: e.id,
          name: e.name,
          inserted_at: e.inserted_at,
          state: e.mode,
          kind: type(^"replay", :string)
        }

    scores =
      from e in Evaluation,
        join: l in RequestLog,
        on: e.request_log_id == l.id,
        join: r in assoc(l, :router),
        where:
          e.evaluated_by_id == ^scope.user.id and r.user_id == ^scope.user.id and r.id in ^ids,
        select: %{
          id: e.id,
          name: e.name,
          inserted_at: e.inserted_at,
          state: e.benchmark_status,
          kind: type(^"rubric", :string)
        }

    all = comparisons |> union_all(^replays) |> union_all(^scores)

    rows =
      Repo.all(
        from e in subquery(all),
          order_by: [desc: e.inserted_at, desc: e.id, desc: e.kind],
          offset: ^offset,
          limit: ^limit
      )

    replay_ids = for %{kind: "replay", id: id} <- rows, do: id

    results =
      if replay_ids == [],
        do: %{},
        else:
          Map.new(
            Repo.all(
              from e in Experiment.visible(scope, ids),
                where: e.id in ^replay_ids,
                select: {e.id, e.result}
            )
          )

    studies = for %{kind: "comparison", id: id} <- rows, do: id

    counts =
      if studies == [],
        do: %{},
        else:
          Repo.all(from p in subquery(progress(scope, ids)), where: p.id in ^studies)
          |> Map.new(&{&1.id, &1})

    Enum.map(rows, fn row ->
      Map.merge(row, %{result: results[row.id], progress: counts[row.id]})
    end)
  end
end
