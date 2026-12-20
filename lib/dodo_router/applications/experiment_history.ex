defmodule DodoRouter.Applications.ExperimentHistory do
  @moduledoc "Paginate all three kinds of experiment together without copying saved results."
  import Ecto.Query
  alias DodoRouter.{Logs.Evaluation, Logs.RequestLog, Pipelines, Repo, Traces.Experiment}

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

    Enum.map(rows, fn row -> Map.put(row, :result, results[row.id]) end)
  end
end
