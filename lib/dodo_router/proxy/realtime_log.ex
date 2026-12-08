defmodule DodoRouter.Proxy.RealtimeLog do
  @moduledoc "Records terminal turns and connection failures for realtime voice sessions."

  alias DodoRouter.{BackgroundTask, Logs, Models, Recordings}
  alias DodoRouter.Models.AudioCost
  alias DodoRouter.Proxy.Fidelity

  def playground_topic(router_id, playground_id),
    do: "playground_voice:#{router_id}:#{playground_id}"

  def record_response(context, response) do
    # Keep the usage breakdown and terminal status. A conversation transcript
    # or audio buffer is neither needed for accounting nor replayable here.
    summary = Map.take(response, ["id", "status", "usage"])
    usage = summary["usage"]

    counts = %{
      prompt_tokens: usage["input_tokens"],
      completion_tokens: usage["output_tokens"],
      total_tokens: usage["total_tokens"],
      cache_read_tokens: get_in(usage, ["input_token_details", "cached_tokens"])
    }

    record_turn(context, summary, :realtime, usage, counts)
  end

  def record_gemini_turn(context, usage, status, {transcript, flags} \\ {%{}, []}) do
    attrs = %{
      prompt_tokens: usage["promptTokenCount"],
      completion_tokens: usage["responseTokenCount"],
      total_tokens: usage["totalTokenCount"],
      cache_read_tokens: usage["cachedContentTokenCount"],
      truncation_flags: flags
    }

    summary = %{"status" => status, "usageMetadata" => usage}

    summary =
      if map_size(transcript) > 0, do: Map.put(summary, "transcript", transcript), else: summary

    record_turn(context, summary, :gemini_live, usage, attrs)
  end

  def record_connection_failure(context, [_ | _] = attempts) do
    last = List.last(attempts)

    context =
      Map.merge(context, %{
        final_provider: last.provider,
        final_model: last.model,
        attempted_steps: attempts
      })

    at = DateTime.utc_now()

    BackgroundTask.start(fn ->
      context
      |> attributes(at)
      |> Map.merge(%{status: "error", http_status: last.http_status || 502})
      |> create_log(context)
    end)
  end

  defp record_turn(context, summary, format, usage, attrs) do
    at = DateTime.utc_now()

    status =
      cond do
        summary["status"] == "failed" -> "error"
        length(Map.get(context, :attempted_steps, [])) > 1 -> "fallback"
        true -> "success"
      end

    BackgroundTask.start(fn ->
      model = Models.get_model_by_id(context.final_provider, context.final_model)
      cost = AudioCost.estimate(model, format, usage)

      context
      |> attributes(at)
      |> Map.merge(attrs)
      |> Map.merge(%{
        status: status,
        estimated_cost_usd: cost,
        list_cost_usd: cost,
        response_body: Jason.encode!(summary)
      })
      |> create_log(context)
    end)
  end

  defp attributes(context, at) do
    attempts = Map.get(context, :attempted_steps, [])

    changes =
      Enum.flat_map(attempts, fn attempt ->
        Fidelity.attribute(attempt[:fidelity_changes] || [], attempt.provider, attempt.position)
      end)

    context
    |> Map.take([
      :router_id,
      :final_provider,
      :final_model,
      :session_id,
      :session_name,
      :end_user_id,
      :traffic_type
    ])
    |> Map.merge(%{
      request_id: Ecto.UUID.generate(),
      call_type: "realtime",
      attempted_steps: Enum.map(attempts, &Map.delete(&1, :fidelity_changes)),
      fidelity_changes: changes,
      recording_id: recording_id(context, at)
    })
  end

  defp recording_id(%{traffic_type: "playground"}, _at), do: nil
  defp recording_id(context, at), do: Recordings.recording_id_at(context.router_id, at)

  defp create_log(attrs, %{traffic_type: "playground", playground_id: id}) when is_binary(id) do
    with {:ok, log} <- Logs.create_log(attrs) do
      summary = %{
        router_id: log.router_id,
        id: log.id,
        model: log.final_model,
        status: log.status,
        total_tokens: log.total_tokens,
        cost_usd: log.estimated_cost_usd
      }

      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        playground_topic(log.router_id, id),
        {:playground_voice_log, summary}
      )
    end
  end

  defp create_log(attrs, _context), do: Logs.create_log(attrs)
end
