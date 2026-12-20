defmodule DodoRouter.Pipelines do
  @moduledoc "Owner-scoped immutable experiment recipes, executions and listening reviews."
  import Ecto.Query
  alias DodoRouter.{Providers, Repo, Routers, Routers.Router}
  alias DodoRouter.Pipelines.{Definition, Experiment, Run, Runner}
  @missing {:error, "Pipeline experiment or sample unavailable."}

  @doc false
  def owned(scope, ids) do
    accessible =
      Repo.all(
        from r in Router, where: r.user_id == ^scope.user.id and r.id in ^ids, select: r.id
      )

    from e in Experiment,
      join: r in Router,
      on: e.router_id == r.id,
      where: r.user_id == ^scope.user.id and e.router_id in ^accessible,
      where: fragment("? <@ ?", e.source_router_ids, type(^accessible, {:array, :binary_id}))
  end

  def list(scope, ids) do
    Repo.all(
      from e in owned(scope, ids),
        order_by: [desc: e.inserted_at],
        limit: 100,
        select: map(e, [:id, :router_id, :name, :status, :inserted_at]),
        select_merge: %{study: fragment("cardinality(?) > 0", e.source_router_ids)}
    )
  end

  @doc false
  def find(scope, ids, id) do
    with {:ok, uuid} <- Ecto.UUID.cast(id),
         %Experiment{} = exp <- Repo.get(owned(scope, ids), uuid) do
      {:ok, exp}
    else
      _ -> @missing
    end
  end

  defp prepare(scope, id, d) do
    with {:ok, plan} <- Definition.compile(d),
         {:ok, uuid} <- Ecto.UUID.cast(id),
         %Router{} = router <- Routers.get_router(scope.user, uuid) do
      keys = for c <- plan.candidates, s <- c.stages, uniq: true, do: s["provider_key_id"]

      if Enum.all?(keys, &Providers.get_provider_key(scope.user, &1)) do
        {:ok, router, plan}
      else
        {:error, "Check the selected provider connections."}
      end
    else
      {:error, _} = error -> error
      _ -> @missing
    end
  end

  def create(scope, id, d) do
    with {:ok, router, plan} <- prepare(scope, id, d) do
      exp =
        Repo.insert!(%Experiment{
          router_id: router.id,
          name: plan.name,
          definition: d,
          status: "draft"
        })

      link(exp)
    end
  end

  @doc false
  def link(exp),
    do:
      {:ok,
       %{
         id: exp.id,
         status: exp.status,
         url: DodoRouterWeb.Endpoint.url() <> "/experiments/pipelines/" <> exp.id
       }}

  def estimate(scope, id, d) do
    with {:ok, router, plan} <- prepare(scope, id, d),
         {:ok, _, total} <- Runner.reserve(scope, router, plan) do
      {:ok,
       %{estimated_max_usd: total, candidates: length(plan.candidates), max_cost_usd: plan.budget}}
    end
  end

  def run(scope, id, d) do
    with {:ok, router, plan} <- prepare(scope, id, d),
         do:
           launch(scope, router, plan, %Experiment{
             router_id: router.id,
             name: plan.name,
             definition: d
           })
  end

  @doc false
  def launch(scope, router, plan, experiment) do
    with {:ok, reserves, total} <- Runner.reserve(scope, router, plan),
         true <- total <= plan.budget do
      {:ok, {exp, jobs}} =
        Repo.transaction(fn ->
          exp =
            Repo.insert!(%{experiment | status: "running"})

          jobs =
            for {scenario, batch} <- Enum.group_by(plan.candidates, &Map.get(&1, :scenario)),
                {candidate, i} <- Enum.with_index(Enum.shuffle(batch)) do
              run =
                Repo.insert!(%Run{
                  experiment_id: exp.id,
                  name: candidate.name,
                  scenario: scenario,
                  variant: Map.get(candidate, :variant),
                  label: if(scenario, do: "#{scenario}-" <> <<?A + i>>, else: <<?A + i>>),
                  status: "running"
                })

              Map.put(candidate, :id, run.id)
            end

          {exp, jobs}
        end)

      Runner.start(scope, router, exp.id, plan, jobs, reserves)
      link(exp)
    else
      false -> {:error, "Estimated spend exceeds the experiment budget."}
      error -> error
    end
  end

  def rerun(scope, ids, id) do
    with {:ok, exp} <- find(scope, ids, id) do
      if exp.source_router_ids == [],
        do: run(scope, exp.router_id, exp.definition),
        else: {:error, "Use trial_from_traffic to recheck the source requests."}
    end
  end

  def get(scope, ids, id, reveal) do
    with {:ok, exp} <- find(scope, ids, id) do
      rows =
        Repo.all(
          from r in Run,
            where: r.experiment_id == ^exp.id,
            order_by: [r.scenario, r.label],
            select: {r, not is_nil(r.wav)}
        )

      unique =
        rows |> Enum.flat_map(fn {r, _} -> r.stages end) |> Enum.uniq_by(& &1["execution_id"])

      result = %{
        "id" => exp.id,
        "name" => exp.name,
        "status" => exp.status,
        "router_id" => exp.router_id,
        "max_cost_usd" => exp.definition["max_cost_usd"],
        "concurrency" => Map.get(exp.definition, "concurrency", 2),
        "cost_usd" => sum(unique, "cost_usd"),
        "runs" => Enum.map(rows, &sample(&1, reveal))
      }

      study = exp.source_router_ids != []
      result = Map.merge(result, %{"study" => study, "objective" => exp.definition["objective"]})

      result =
        if reveal and study,
          do:
            Map.merge(result, %{
              "summary" =>
                DodoRouter.Pipelines.Trials.summary(result["runs"],
                  status: exp.status,
                  cases: length(exp.definition["cases"] || []),
                  speech:
                    Enum.any?(get_in(exp.baseline, ["sources"]) || [], &is_map(&1["speech"]))
                ),
              "sources" => get_in(exp.baseline, ["sources"])
            }),
          else: result

      {:ok, if(reveal, do: Map.put(result, "definition", exp.definition), else: result)}
    end
  end

  defp sum(stages, k), do: Enum.reduce(stages, 0, &(&1[k] + &2))

  defp sample({r, audio}, reveal) do
    last = List.last(r.stages)
    first = get_in(last, ["metrics", "first_audio_ms"])

    result = %{
      "id" => r.id,
      "label" => r.label,
      "scenario" => r.scenario,
      "status" => r.status,
      "completed_stages" => length(r.stages),
      "ratings" => r.ratings,
      "audio" => audio,
      "elapsed_ms" => sum(r.stages, "elapsed_ms"),
      "cost_usd" => sum(r.stages, "cost_usd"),
      "first_audio_ms" => if(first, do: sum(Enum.drop(r.stages, -1), "elapsed_ms") + first),
      "output" => last && last["output"]
    }

    metrics = (last && last["metrics"]) || %{}

    result =
      Map.merge(
        result,
        Map.take(metrics, ~w(interrupt_after_ms discarded_ms starvation_ms duration_ms))
      )

    result =
      if Map.has_key?(metrics, "speech_queue_ms") do
        result
        |> Map.merge(
          Map.take(metrics, ~w(first_sentence_ms first_audio_ms speech_queue_ms writer_queue_ms))
        )
        |> Map.put("elapsed_ms", metrics["wall_ms"] || result["elapsed_ms"])
      else
        result
      end

    if reveal,
      do:
        Map.merge(result, %{
          "name" => r.name,
          "variant" => r.variant,
          "stages" => r.stages,
          "error" => r.error
        }),
      else: result
  end

  def audio(scope, ids, id, run_id) do
    with {:ok, exp} <- find(scope, ids, id),
         {:ok, rid} <- Ecto.UUID.cast(run_id),
         wav when is_binary(wav) <-
           Repo.one(
             from r in Run, where: r.experiment_id == ^exp.id and r.id == ^rid, select: r.wav
           ) do
      {:ok, wav}
    else
      _ -> @missing
    end
  end

  @doc "Record a single blind choice for the full scenario without inventing numerical ratings."
  def prefer(scope, ids, id, scenario, choice) do
    with {:ok, exp} <- find(scope, ids, id),
         true <-
           exp.source_router_ids != [] and exp.status in ["completed", "failed"] and
             scenario in 1..20 do
      Repo.transaction(fn ->
        runs =
          Repo.all(
            from r in Run,
              where: r.experiment_id == ^exp.id and r.scenario == ^scenario,
              order_by: r.id,
              lock: "FOR UPDATE"
          )

        unless length(runs) >= 2 and Enum.all?(runs, &(&1.status == "completed")) and
                 (choice == "tie" or Enum.any?(runs, &(&1.id == choice))) do
          Repo.rollback("Choose a completed pair from this scenario.")
        end

        Enum.each(runs, fn run ->
          decision =
            cond do
              choice == "tie" -> "tie"
              choice == run.id -> "preferred"
              true -> "other"
            end

          ratings = [
            %{"source" => "preference", "choice" => decision}
            | Enum.reject(run.ratings, &(&1["source"] == "preference"))
          ]

          Repo.update!(Ecto.Changeset.change(run, ratings: ratings))
        end)
      end)
    else
      false -> @missing
      error -> error
    end
  end

  def rate(scope, ids, id, run_id, score, note, source)
      when score in 1..5 and is_binary(note) and source in ["human", "automated"] do
    with {:ok, exp} <- find(scope, ids, id),
         {:ok, rid} <- Ecto.UUID.cast(run_id),
         true <- String.length(note) <= 2000 do
      Repo.transaction(fn ->
        r =
          Repo.one(
            from r in Run,
              where: r.experiment_id == ^exp.id and r.id == ^rid and r.status == "completed",
              lock: "FOR UPDATE"
          )

        if !r, do: Repo.rollback("Choose a completed sample.")
        rating = %{"source" => source, "score" => score, "note" => note}
        ratings = [rating | Enum.reject(r.ratings, &(&1["source"] == source))]
        Repo.update!(Ecto.Changeset.change(r, ratings: ratings))
        %{id: exp.id, run_id: rid, ratings: ratings}
      end)
    else
      _ -> @missing
    end
  end

  def rate(_, _, _, _, _, _, _), do: {:error, "Rate a sample from 1 to 5."}

  def cancel(scope, ids, id) do
    with {:ok, exp} <- find(scope, ids, id) do
      Runner.stop(exp.id, "cancelled")
      link(Repo.reload!(exp))
    end
  end
end
