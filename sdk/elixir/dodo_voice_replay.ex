defmodule DodoVoiceReplay do
  @moduledoc """
  Run a paid, single-turn Gemini Live or OpenAI Realtime replay with an application-owned tool handler.
  The caller supplies an authenticated MCP client and dispatches allowed tools.
  Neither the handler nor a submitted batch is retried.
  """

  @doc """
  `mcp.(tool_name, arguments)` and `handler.(call)` return
  `{:ok, string_keyed_map}` or `{:error, reason}`. Callbacks run in tasks.

  Returns `{:ok, completed_snapshot}` on success. After launch, failures
  include the replay ID as `{:error, {replay_id, reason}}`.
  """
  def run(args, mcp, handler, opts \\ [])
      when is_map(args) and is_function(mcp, 2) and is_function(handler, 1) do
    config = %{
      poll: Keyword.get(opts, :poll_ms, 250),
      round: Keyword.get(opts, :round_ms, 25_000),
      timeout: Keyword.get(opts, :timeout_ms, 120_000),
      mcp: mcp,
      handler: handler
    }

    if config.poll in 1..2_000 and config.round in 1..25_000 and config.timeout in 1..300_000 do
      deadline = now() + config.timeout

      case bounded(deadline, fn ->
             mcp.("replay_voice_turn", Map.put(args, "tool_mode", "live"))
           end) do
        {:ok, %{"replay_id" => id}} when is_binary(id) and id != "" ->
          case poll(config, id, deadline, MapSet.new()) do
            {:ok, _} = ok -> ok
            {:error, reason} -> {:error, {id, reason}}
          end

        {:error, _} = error ->
          error

        _ ->
          {:error, :invalid_start}
      end
    else
      {:error, :invalid_timeout}
    end
  end

  defp poll(config, id, deadline, sent) do
    case bounded(deadline, fn -> config.mcp.("get_voice_replay", %{"replay_id" => id}) end) do
      {:ok, %{"status" => "completed"} = result} ->
        {:ok, result}

      {:ok, %{"status" => "failed"} = result} ->
        {:error, result}

      {:ok, %{"status" => "running"}} ->
        next(config, id, deadline, sent)

      {:ok, %{"status" => "waiting_for_tools", "round_id" => round, "calls" => calls}} ->
        cond do
          MapSet.member?(sent, round) ->
            next(config, id, deadline, sent)

          not valid_round?(round, calls) ->
            {:error, :invalid_round}

          true ->
            with {:ok, _} <-
                   bounded(min(deadline, now() + config.round), fn ->
                     submit(config, id, round, calls)
                   end) do
              next(config, id, deadline, MapSet.put(sent, round))
            end
        end

      {:error, _} = error ->
        error

      _ ->
        {:error, :invalid_snapshot}
    end
  end

  defp next(config, id, deadline, sent) do
    Process.sleep(max(0, min(config.poll, deadline - now())))
    poll(config, id, deadline, sent)
  end

  defp valid_round?(round, calls) do
    is_binary(round) and round != "" and is_list(calls) and calls != [] and
      Enum.all?(calls, fn
        %{"id" => id, "name" => name} = call
        when is_binary(id) and id != "" and is_binary(name) and name != "" ->
          is_map(Map.get(call, "args", %{}))

        _ ->
          false
      end) and Enum.uniq_by(calls, & &1["id"]) == calls
  end

  defp submit(config, id, round, calls) do
    results =
      Enum.reduce_while(calls, [], fn call, acc ->
        case config.handler.(Map.put_new(call, "args", %{})) do
          {:ok, response} when is_map(response) ->
            {:cont, [%{"id" => call["id"], "response" => response} | acc]}

          {:error, _} = error ->
            {:halt, error}

          _ ->
            {:halt, {:error, :invalid_tool_result}}
        end
      end)

    case results do
      {:error, _} = error ->
        error

      list ->
        config.mcp.("submit_voice_tool_results", %{
          "replay_id" => id,
          "round_id" => round,
          "results" => Enum.reverse(list)
        })
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp bounded(deadline, fun) do
    left = deadline - now()

    if left > 0 do
      task =
        Task.async(fn ->
          try do
            fun.()
          catch
            _, _ -> {:error, :callback_failed}
          end
        end)

      case Task.yield(task, left) || Task.shutdown(task, :brutal_kill) do
        {:ok, {:ok, map}} when is_map(map) -> {:ok, map}
        {:ok, {:error, _} = error} -> error
        nil -> {:error, :timeout}
        _ -> {:error, :invalid_callback_result}
      end
    else
      {:error, :timeout}
    end
  end
end
