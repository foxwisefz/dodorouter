defmodule DodoRouter.Traces.Fork do
  @moduledoc """
  Recompute a bounded set of independent text requests against one candidate.
  Each request starts on its original schedule with its own frozen history.
  """
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Repo, Replays, Routers.Router}

  @max_requests 10
  @max_spread_ms 20_000
  @timeout_ms 45_000

  def run(%Scope{user: %{id: owner} = user}, session_id, ids, target, allowed)
      when is_binary(session_id) and session_id != "" and is_list(allowed) and
             is_list(ids) and length(ids) in 1..@max_requests do
    with {:ok, candidate} <- candidate(target),
         {:ok, sources} <- sources(owner, session_id, ids, allowed),
         {:ok, _} <-
           Replays.build_step(
             user,
             hd(sources).router_id,
             candidate.provider_key_id,
             candidate.model
           ),
         :ok <- preflight(sources) do
      {:ok, Map.put(dispatch(user, sources, candidate), :session_id, session_id)}
    else
      {:error, :provider_key_not_found} -> {:error, "Choose a provider key you own."}
      error -> error
    end
  end

  def run(_, _, _, _, _), do: {:error, "Select 1 to 10 original requests from one conversation."}

  defp candidate(%{provider_key_id: key, model: model} = target)
       when is_binary(model) and byte_size(model) <= 255 do
    prompt = target[:system_prompt]

    with {:ok, id} <- Ecto.UUID.cast(key),
         true <- String.trim(model) != "",
         true <- is_nil(prompt) or (is_binary(prompt) and byte_size(prompt) <= 65_536) do
      {:ok,
       %{
         provider_key_id: id,
         model: String.trim(model),
         system_prompt: prompt,
         traffic_type: "conversation_fork"
       }}
    else
      _ -> {:error, "Choose a provider key, a model and an optional system prompt up to 64 KiB."}
    end
  end

  defp candidate(_), do: {:error, "Choose a provider key and model."}

  defp sources(owner, session_id, ids, allowed) do
    valid = for id <- ids, {:ok, uuid} <- [Ecto.UUID.cast(id)], do: uuid

    # Replays.replay follows a child to its root. Only original requests are eligible.
    rows =
      Repo.all(
        from l in RequestLog,
          join: r in Router,
          on: r.id == l.router_id,
          where:
            r.user_id == ^owner and l.router_id in ^allowed and
              l.session_id == ^session_id and l.id in ^valid and is_nil(l.replayed_from_id)
      )

    if length(rows) == length(ids),
      do: {:ok, Enum.sort_by(rows, &{start_ms(&1), &1.id})},
      else:
        {:error,
         "Choose distinct original requests in this conversation and the allowed routers."}
  end

  defp preflight(sources) do
    cond do
      length(sources) > 1 and Enum.any?(sources, &(is_nil(&1.latency_ms) or &1.latency_ms < 0)) ->
        {:error, "Replay requests without timing individually."}

      start_ms(List.last(sources)) - start_ms(hd(sources)) > @max_spread_ms ->
        {:error, "Choose requests whose starts are within 20 seconds."}

      invalid =
          Enum.find(sources, fn l ->
            l.call_type in ["speech", "realtime"] or not is_nil(Replays.replay_blocker(l))
          end) ->
        {:error,
         "Request #{invalid.id} cannot be replayed. Select text requests with complete messages."}

      true ->
        :ok
    end
  end

  # Logs carry the completion time. Sorting by completion would invert
  # concurrent requests when a later one finished faster.
  defp start_ms(log),
    do: DateTime.to_unix(log.inserted_at, :millisecond) - max(log.latency_ms || 0, 0)

  defp now, do: System.monotonic_time(:millisecond)

  defp dispatch(user, sources, target) do
    first = start_ms(hd(sources))
    timed = Enum.map(sources, &{&1, start_ms(&1) - first})
    start = now()

    # Launch every timer together. A slow provider cannot delay another
    # request, and a failed task never retries an already paid call.
    results =
      Task.Supervisor.async_stream_nolink(
        DodoRouter.EvaluationTaskSupervisor,
        timed,
        fn {log, offset} ->
          Process.sleep(max(start + offset - now(), 0))
          dispatched = now() - start
          {dispatched, Replays.replay(user, log, target)}
        end,
        max_concurrency: @max_requests,
        ordered: true,
        timeout: @timeout_ms,
        on_timeout: :kill_task
      )

    comparisons = Enum.zip_with(timed, results, &comparison/2)
    %{elapsed_ms: now() - start, comparisons: comparisons}
  end

  defp comparison({log, offset}, result) do
    {dispatched, replay, error} =
      case result do
        {:ok, {time, {:ok, replay}}} -> {time, replay, nil}
        {:ok, {time, {:error, _}}} -> {time, nil, "Replay did not produce a log."}
        {:exit, :timeout} -> {nil, nil, "Timed out. Check logs before retrying."}
        {:exit, _} -> {nil, nil, "Replay stopped. Check logs before retrying."}
      end

    %{
      original_id: log.id,
      replay_id: replay && replay.id,
      original_model: log.final_model,
      replay_model: replay && replay.final_model,
      original_status: log.status,
      replay_status: if(replay, do: replay.status, else: "error"),
      original_latency_ms: log.latency_ms,
      replay_latency_ms: replay && replay.latency_ms,
      original_cost_usd: log.estimated_cost_usd,
      replay_cost_usd: replay && replay.estimated_cost_usd,
      offset_ms: offset,
      dispatched_ms: dispatched,
      error: error
    }
  end
end
