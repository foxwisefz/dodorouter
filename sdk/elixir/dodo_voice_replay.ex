defmodule DodoVoiceReplay do
  @moduledoc """
  Run a paid single-turn or continuous Gemini Live or OpenAI Realtime replay with an application-owned tool handler.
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
    start("replay_voice_turn", args, mcp, handler, opts)
  end

  @doc """
  Replay the whole session with a fresh provider history and live tools.
  Pass session_id, provider_key_id and model as string keys. Use a separate
  handler closure for each candidate to isolate application state.
  This helper requests live tools. For gpt-live-1.2 supply "gpt_live_backend"
  explicitly for separately billed delegation. For gemini-live-duplex-1 and
  gpt-live-1.2 omit voice, thinking_level and setup. For a microphone-only
  control, call replay_voice_session directly with tool_mode disabled.

  With listener.playback_source set to application, pass playback_pid: pid
  to receive {:dodo_playback_window, window} once per open step. Use an
  independent backend process to call report_playback/4 as playback changes.

  Polls while the handler runs. When a round disappears the local task is
  killed and its result discarded. External effects cannot be undone.
  The default timeout is 690 seconds. Returns the same shape as run/4.
  """
  def run_session(args, mcp, handler, opts \\ [])
      when is_map(args) and is_function(mcp, 2) and is_function(handler, 1) do
    start("replay_voice_session", Map.delete(args, "log_id"), mcp, handler, opts)
  end

  @doc "Report one simulated playback transition against the window that triggered it."
  def report_playback(mcp, %{"replay_id" => id, "step" => step}, name, audio_id) do
    mcp.("report_voice_playback", %{
      "replay_id" => id,
      "step" => step,
      "name" => name,
      "audio_id" => audio_id
    })
  end

  @doc """
  Summarize two completed session snapshots without making any provider calls.
  Historical runs need matching input tracks. Counterfactual runs need the same opening and listener rules.
  """
  def compare_sessions(
        %{"status" => "completed", "timeline" => a} = left,
        %{"status" => "completed", "timeline" => b} = right
      )
      when is_list(a) and is_list(b) do
    inputs = fn events -> Enum.filter(events, &(&1["type"] == "microphone")) end

    case inputs.(a) do
      [] ->
        {:error, :missing_inputs}

      clips ->
        same =
          case {left["mode"], right["mode"]} do
            {"counterfactual", "counterfactual"} ->
              is_map(left["listener"]) and left["listener"] == right["listener"] and
                hd(clips) == List.first(inputs.(b))

            {m, m} when m in [nil, "historical"] ->
              clips == inputs.(b)

            _ ->
              false
          end

        if same,
          do: {:ok, %{left: summary(left), right: summary(right)}},
          else: {:error, :different_inputs}
    end
  end

  def compare_sessions(_, _), do: {:error, :incomplete_replay}

  defp summary(run) do
    events = run["timeline"]

    %{
      mode: run["mode"] || "historical",
      simulated_followups:
        Enum.count(events, &(&1["type"] == "listener_decision" and is_binary(&1["log_id"]))),
      listener_decisions: Enum.filter(events, &(&1["type"] == "listener_decision")),
      model: run["model"],
      provider: run["provider"],
      log_id: run["log_id"],
      first_generated_audio_ms:
        Enum.find_value(events, fn e ->
          if e["type"] == "first_reply_audio", do: e["offset_ms"]
        end),
      first_playback_ms: nil,
      first_simulated_playback_ms:
        Enum.find_value(events, fn
          %{"type" => "playback.started", "evidence" => "simulated", "offset_ms" => ms} -> ms
          _ -> nil
        end),
      list_cost_usd: run["list_cost_usd"],
      cost_usd: run["cost_usd"],
      tools:
        events |> Enum.filter(&(&1["type"] == "tool_call")) |> Enum.frequencies_by(& &1["name"]),
      interruptions: Enum.count(events, &(&1["type"] == "interrupted")),
      cancelled_calls:
        Enum.sum(for %{"type" => "tool_cancelled", "ids" => ids} <- events, do: length(ids))
    }
  end

  defp start(tool, args, mcp, handler, opts) do
    session? = tool == "replay_voice_session"
    limit = if session?, do: 690_000, else: 300_000

    config = %{
      session?: session?,
      playback_pid: Keyword.get(opts, :playback_pid),
      last_window: :atomics.new(1, []),
      poll: Keyword.get(opts, :poll_ms, 250),
      round: Keyword.get(opts, :round_ms, 25_000),
      timeout: Keyword.get(opts, :timeout_ms, if(session?, do: limit, else: 120_000)),
      mcp: mcp,
      handler: handler
    }

    if config.poll in 1..2_000 and config.round in 1..25_000 and config.timeout in 1..limit do
      deadline = now() + config.timeout

      case bounded(deadline, fn ->
             mcp.(tool, Map.put(args, "tool_mode", "live"))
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
    handle_snapshot(snapshot(config, id, deadline), config, id, deadline, sent)
  end

  defp snapshot(config, id, deadline) do
    result = bounded(deadline, fn -> config.mcp.("get_voice_replay", %{"replay_id" => id}) end)

    with pid when is_pid(pid) <- config.playback_pid,
         {:ok, %{"playback_window" => %{"step" => step} = window}} when step in 1..32 <- result,
         true <- step > :atomics.get(config.last_window, 1) do
      :atomics.put(config.last_window, 1, step)
      send(pid, {:dodo_playback_window, Map.put(window, "replay_id", id)})
    end

    result
  end

  defp handle_snapshot(reply, config, id, deadline, sent) do
    case reply do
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

          config.session? ->
            until = min(deadline, now() + config.round)
            sent = MapSet.put(sent, round)

            case session_round(config, id, round, calls, until) do
              {:changed, snapshot} -> handle_snapshot(snapshot, config, id, deadline, sent)
              {:ok, _} -> next(config, id, deadline, sent)
              {:error, _} = error -> error
            end

          true ->
            with {:ok, _} <-
                   bounded(min(deadline, now() + config.round), fn ->
                     with {:ok, results} <- dispatch(config, calls),
                          do: submit(config, id, round, results)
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

  defp session_round(config, id, round, calls, until) do
    task = Task.async(fn -> invoke(fn -> dispatch(config, calls) end) end)

    try do
      watch(task, config, id, round, until)
    after
      Task.shutdown(task, :brutal_kill)
    end
  end

  # Keep the microphone stream independent of application latency. Check
  # ownership again immediately before submission, even for fast handlers.
  defp watch(task, config, id, round, until) do
    result = Task.yield(task, max(0, min(config.poll, until - now())))

    case snapshot(config, id, until) do
      {:ok, %{"status" => "waiting_for_tools", "round_id" => ^round}} ->
        case result do
          nil -> watch(task, config, id, round, until)
          {:ok, {:ok, results}} -> submit_session(config, id, round, results, until)
          {:ok, {:error, _} = error} -> error
          _ -> {:error, :callback_failed}
        end

      changed ->
        {:changed, changed}
    end
  end

  defp submit_session(config, id, round, results, until) do
    case bounded(until, fn -> submit(config, id, round, results) end) do
      {:error, _} = error ->
        # Cancellation can still win the server's conditional update.
        case snapshot(config, id, until) do
          {:ok, %{"status" => "waiting_for_tools", "round_id" => ^round}} -> error
          {:ok, _} = changed -> {:changed, changed}
          _ -> error
        end

      ok ->
        ok
    end
  end

  defp dispatch(config, calls) do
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
        {:ok, Enum.reverse(list)}
    end
  end

  defp submit(config, id, round, results) do
    config.mcp.("submit_voice_tool_results", %{
      "replay_id" => id,
      "round_id" => round,
      "results" => results
    })
  end

  defp now, do: System.monotonic_time(:millisecond)

  defp invoke(fun) do
    fun.()
  catch
    _, _ -> {:error, :callback_failed}
  end

  defp bounded(deadline, fun) do
    left = deadline - now()

    if left > 0 do
      task = Task.async(fn -> invoke(fun) end)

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
