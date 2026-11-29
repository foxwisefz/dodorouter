defmodule DodoRouter.Proxy.RealtimeLog do
  @moduledoc "Records one usage row per upstream response.done event in a voice session."

  alias DodoRouter.{BackgroundTask, Logs, Models, Recordings}
  alias DodoRouter.Models.AudioCost
  alias DodoRouter.Proxy.Fidelity

  def record_response(context, response) do
    # Keep the usage breakdown and terminal status. A conversation transcript
    # or audio buffer is neither needed for accounting nor replayable here.
    summary = Map.take(response, ["id", "status", "usage"])
    at = DateTime.utc_now()
    BackgroundTask.start(fn -> persist(context, summary, at) end)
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
      |> Logs.create_log()
    end)
  end

  defp persist(context, summary, at) do
    usage = summary["usage"] || %{}
    model = Models.get_model_by_id(context.final_provider, context.final_model)
    cost = AudioCost.estimate(model, :realtime, usage)

    status =
      cond do
        summary["status"] == "failed" -> "error"
        length(Map.get(context, :attempted_steps, [])) > 1 -> "fallback"
        true -> "success"
      end

    context
    |> attributes(at)
    |> Map.merge(%{
      status: status,
      prompt_tokens: usage["input_tokens"],
      completion_tokens: usage["output_tokens"],
      total_tokens: usage["total_tokens"],
      cache_read_tokens: get_in(usage, ["input_token_details", "cached_tokens"]),
      estimated_cost_usd: cost,
      list_cost_usd: cost,
      response_body: Jason.encode!(summary)
    })
    |> Logs.create_log()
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
      :end_user_id
    ])
    |> Map.merge(%{
      request_id: Ecto.UUID.generate(),
      call_type: "realtime",
      attempted_steps: Enum.map(attempts, &Map.delete(&1, :fidelity_changes)),
      fidelity_changes: changes,
      recording_id: Recordings.recording_id_at(context.router_id, at)
    })
  end
end
