defmodule DodoRouter.Pipelines.Runner do
  @moduledoc "Execute shared stage prefixes once, with bounded concurrency and persisted partial results."
  import Ecto.Query
  alias DodoRouter.Repo
  alias DodoRouter.Pipelines.{Experiment, Run, Executor}
  @supervisor DodoRouter.EvaluationTaskSupervisor

  def reserve(scope, router, plan) do
    prefixes =
      plan.candidates
      |> Enum.flat_map(fn c -> Enum.scan(c.stages, [], fn s, p -> p ++ [s] end) end)
      |> Enum.uniq()

    Enum.reduce_while(prefixes, {:ok, %{}, 0}, fn prefix, {:ok, prices, total} ->
      bytes =
        case Enum.at(prefix, -2) do
          nil -> byte_size(plan.input)
          prev -> Map.get(prev, "max_tokens", 800) * 8
        end

      case Executor.estimate(scope, router, List.last(prefix), bytes) do
        {:ok, price} -> {:cont, {:ok, Map.put(prices, prefix, price), total + price}}
        error -> {:halt, error}
      end
    end)
  end

  def start(scope, router, id, plan, jobs, reserves) do
    context = %{
      scope: scope,
      router: router,
      id: id,
      concurrency: plan.concurrency,
      reserves: reserves
    }

    case Task.Supervisor.start_child(@supervisor, fn ->
           try do
             wave(context, [{jobs, [], [], plan.input}])

             failed =
               Repo.exists?(
                 from r in Run, where: r.experiment_id == ^id and r.status != "completed"
               )

             stop(id, if(failed, do: "failed", else: "completed"))
           rescue
             _ -> stop(id, "failed")
           catch
             :exit, _ -> stop(id, "failed")
           end
         end) do
      {:ok, _} -> :ok
      _ -> stop(id, "failed")
    end
  end

  defp wave(_, []), do: :ok

  defp wave(ctx, paths) do
    groups =
      for {jobs, prefix, history, input} <- paths,
          {stage, children} <- Enum.group_by(jobs, &hd(&1.stages)) do
        {children, prefix ++ [stage], history, input}
      end

    # Casts fan out into multiple paid requests. Keep one active stream at
    # a time so samples never compete for the same speech connection.
    speech? = Enum.any?(groups, fn {_, prefix, _, _} -> List.last(prefix)["type"] == "speech" end)

    results =
      Task.Supervisor.async_stream_nolink(
        @supervisor,
        groups,
        fn {_, prefix, _, input} ->
          execute(ctx, prefix, input)
        end,
        max_concurrency: if(speech?, do: 1, else: ctx.concurrency),
        timeout: 180_000,
        on_timeout: :kill_task
      )

    next =
      Stream.zip(groups, results)
      |> Enum.flat_map(fn {{jobs, prefix, history, _}, outcome} ->
        ids = Enum.map(jobs, & &1.id)
        query = from r in Run, where: r.id in ^ids and r.status == "running"

        case outcome do
          {:ok, {:ok, result}} ->
            stage = List.last(prefix)

            step = %{
              "id" => stage["id"],
              "type" => stage["type"],
              "execution_id" => Ecto.UUID.generate(),
              "output" => result.output,
              "cost_usd" => result.cost_usd,
              "metrics" => result.metrics,
              "elapsed_ms" => result.metrics["elapsed_ms"]
            }

            stages = history ++ [step]
            {finished, remaining} = Enum.split_with(jobs, &(length(&1.stages) == 1))
            completed = Enum.map(finished, & &1.id)

            Repo.update_all(from(r in query, where: r.id in ^completed),
              set: [stages: stages, status: "completed", wav: result.wav]
            )

            Repo.update_all(query, set: [stages: stages])

            if remaining == [],
              do: [],
              else: [
                {Enum.map(remaining, &%{&1 | stages: tl(&1.stages)}), prefix, stages,
                 result.output}
              ]

          failure ->
            message =
              case failure do
                {:ok, {:error, msg}} when is_binary(msg) -> msg
                _ -> "Stage failed or timed out."
              end

            Repo.update_all(query, set: [status: "failed", error: message])
            []
        end
      end)

    wave(ctx, next)
  end

  defp execute(ctx, prefix, input) do
    stage = List.last(prefix)
    price = Map.fetch!(ctx.reserves, prefix)

    cancelled? = fn ->
      !Repo.exists?(from e in Experiment, where: e.id == ^ctx.id and e.status == "running")
    end

    with {:ok, current} <- Executor.estimate(ctx.scope, ctx.router, stage, byte_size(input)),
         true <- current <= price,
         {:ok, result} <- Executor.execute(ctx.scope, ctx.router, stage, input, cancelled?),
         true <- result.cost_usd <= price do
      {:ok, result}
    else
      false -> {:error, "Stage exceeded its cost reservation."}
      error -> error
    end
  end

  def stop(id, status) do
    Repo.transaction(fn ->
      Repo.update_all(from(e in Experiment, where: e.id == ^id and e.status == "running"),
        set: [status: status]
      )

      Repo.update_all(from(r in Run, where: r.experiment_id == ^id and r.status == "running"),
        set: [status: status]
      )
    end)
  end

  def recover_interrupted do
    for id <- Repo.all(from e in Experiment, where: e.status == "running", select: e.id),
        do: stop(id, "failed")
  end
end
