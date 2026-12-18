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
          nil -> byte_size(input(plan, hd(prefix)))
          prev -> Map.get(prev, "max_tokens", 800) * 8
        end

      case Executor.estimate(scope, router, List.last(prefix), bytes) do
        {:ok, price} -> {:cont, {:ok, Map.put(prices, prefix, price), total + price}}
        error -> {:halt, error}
      end
    end)
  end

  defp input(plan, %{scenario: n}), do: Map.fetch!(plan.inputs, n)
  defp input(plan, _), do: plan.input

  def start(scope, router, id, plan, jobs, reserves) do
    context = %{
      scope: scope,
      router: router,
      id: id,
      concurrency: plan.concurrency,
      started: now(),
      reserves: reserves
    }

    case Task.Supervisor.start_child(@supervisor, fn ->
           try do
             paths =
               for {_, batch} <- Enum.group_by(jobs, &Map.get(&1, :scenario)) do
                 {batch, [], [], input(plan, hd(hd(batch).stages))}
               end

             wave(context, paths)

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

  # Stage types are invariant across variations. Connect the last writer
  # directly to the speech queue, regardless of any earlier text stages.
  defp wave(
         ctx,
         [{[%{stages: [%{"type" => "text"}, %{"type" => "speech"}]} | _], _, _, _} | _] = paths
       ) do
    queued = now()
    {:ok, queue} = Agent.start_link(fn -> %{} end)

    try do
      batches = groups(paths)

      results =
        Task.Supervisor.async_stream_nolink(
          @supervisor,
          batches,
          &write(ctx, queue, queued, &1),
          max_concurrency: ctx.concurrency,
          timeout: 180_000,
          on_timeout: :kill_task
        )

      Stream.zip(batches, results)
      |> Stream.each(fn
        {{jobs, _, _, _}, {:exit, _}} ->
          Repo.update_all(running(jobs),
            set: [status: "failed", error: "Writer failed or timed out."]
          )

        _ ->
          :ok
      end)
      |> Stream.run()

      # All submissions originate in the writer tasks. Drain pending
      # continuations before deciding the experiment's terminal state.
      Agent.get(queue, fn _ -> :drained end, :infinity)
    after
      if Process.alive?(queue), do: Agent.stop(queue)
    end
  end

  defp wave(ctx, paths) do
    run_wave(ctx, groups(paths))
  end

  defp groups(paths) do
    for {jobs, prefix, history, input} <- paths,
        {stage, children} <- Enum.group_by(jobs, &hd(&1.stages)) do
      {children, prefix ++ [stage], history, input}
    end
  end

  defp run_wave(ctx, groups) do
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

            step = step(stage, result)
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

  defp step(stage, result) do
    %{
      "id" => stage["id"],
      "type" => stage["type"],
      "execution_id" => Ecto.UUID.generate(),
      "output" => result.output,
      "cost_usd" => result.cost_usd,
      "metrics" => result.metrics,
      "elapsed_ms" => result.metrics["elapsed_ms"]
    }
  end

  defp running(jobs) do
    ids = Enum.map(jobs, & &1.id)
    from r in Run, where: r.id in ^ids and r.status == "running"
  end

  defp write(ctx, queue, queued, {jobs, prefix, history, input}) do
    takes = Enum.group_by(jobs, &List.last(&1.stages))

    opening = fn first, _started ->
      ready = now()

      for {stage, runs} <- takes do
        Agent.cast(queue, fn pending ->
          # A timed-out or failed writer must not start a stale request.
          if Repo.exists?(running(runs)) do
            wait = now() - ready
            part = preview(ctx, prefix, stage, first, nil, false)
            Map.put(pending, hd(runs).id, {part, wait})
          else
            pending
          end
        end)
      end

      :ok
    end

    case execute(ctx, prefix, input, opening) do
      {:ok, result} ->
        ready = now()
        writer = step(List.last(prefix), result)
        writer = put_in(writer, ["metrics", "writer_queue_ms"], result.writer_started - queued)
        stages = history ++ [writer]
        Repo.update_all(running(jobs), set: [stages: stages])

        for {stage, runs} <- takes do
          Agent.cast(queue, fn pending ->
            {{partial, wait}, rest} = Map.pop(pending, hd(runs).id, {{:ok, nil}, now() - ready})

            outcome =
              with {:ok, part} <- partial do
                preview(ctx, prefix, stage, result.output, part, true)
              end

            save_take(ctx, runs, stages, stage, outcome, result.writer_started, wait)
            rest
          end)
        end

      {:error, msg} ->
        Repo.update_all(running(jobs), set: [status: "failed", error: msg])
    end
  end

  defp preview(ctx, prefix, stage, text, partial, final?) do
    reserved = Map.fetch!(ctx.reserves, prefix ++ [stage])

    task =
      Task.Supervisor.async_nolink(@supervisor, fn ->
        Executor.preview(
          ctx.scope,
          ctx.router,
          stage,
          text,
          fn -> cancelled?(ctx.id) end,
          reserved,
          partial,
          final?
        )
      end)

    case Task.yield(task, 180_000) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, "Speech stage failed or timed out."}
    end
  end

  defp save_take(ctx, runs, history, stage, {:ok, result}, started, wait) do
    writer = List.last(history)["metrics"]

    timing = %{
      "wall_ms" => now() - ctx.started,
      "writer_queue_ms" => writer["writer_queue_ms"],
      "first_sentence_ms" => writer["first_sentence_ms"],
      "speech_queue_ms" => wait,
      "first_audio_ms" =>
        result.speech_started - started + result.metrics["first_audio_ms"] - wait
    }

    speech = step(stage, %{result | metrics: Map.merge(result.metrics, timing)})

    Repo.update_all(running(runs),
      set: [stages: history ++ [speech], status: "completed", wav: result.wav]
    )
  end

  defp save_take(_, runs, _, _, {:error, msg}, _, _) do
    Repo.update_all(running(runs), set: [status: "failed", error: msg])
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp cancelled?(id),
    do: !Repo.exists?(from e in Experiment, where: e.id == ^id and e.status == "running")

  defp execute(ctx, prefix, input, opening \\ nil) do
    stage = List.last(prefix)
    price = Map.fetch!(ctx.reserves, prefix)

    cancelled? = fn -> cancelled?(ctx.id) end

    with {:ok, current} <- Executor.estimate(ctx.scope, ctx.router, stage, byte_size(input)),
         true <- current <= price,
         {:ok, result} <-
           Executor.execute(ctx.scope, ctx.router, stage, input, cancelled?, opening),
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
