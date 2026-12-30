defmodule DodoRouter.Proxy.RealtimeLog do
  @moduledoc "Records terminal turns and connection failures for realtime voice sessions."

  alias DodoRouter.{Activity, BackgroundTask, Logs, Models, Recordings, Repo}
  alias DodoRouter.Logs.{PendingLog, RequestLog}
  alias DodoRouter.Models.AudioCost
  alias DodoRouter.Proxy.{Fidelity, GeminiLiveSetup, OpenAIRealtimeTools, RealtimeLogWriter}

  def playground_topic(router_id, playground_id),
    do: "playground_voice:#{router_id}:#{playground_id}"

  def openai_reporter(context) do
    submit = ordered_submitter()

    fn
      :response_done, %{response: response, capture: capture, log_id: request_id} = payload ->
        record_response(context, response, capture, request_id, submit, payload[:request_body])

      :tool_result, %{log_id: request_id, result: {result, flags}} ->
        submit.(fn ->
          update_openai_summary(context.router_id, request_id, fn summary, prior_flags ->
            {results, flags} =
              OpenAIRealtimeTools.append(
                {summary["tool_results"] || [], Enum.uniq(prior_flags ++ flags)},
                result
              )

            {Map.put(summary, "tool_results", results), flags}
          end)
        end)

      :input_transcript, %{log_id: request_id, text: text, flags: flags} ->
        submit.(fn -> update_input_transcript(context.router_id, request_id, text, flags) end)
    end
  end

  def gemini_reporter(%{router: router} = context, setup) do
    context = Map.put(context, :captured_setup, GeminiLiveSetup.capture(setup))
    submit = ordered_submitter()
    step = %{provider: context.final_provider, model: context.final_model}
    traffic = Map.get(context, :traffic_type, "proxy")

    start = fn request_id ->
      pending =
        PendingLog.build(router, request_id, step, true, traffic)
        |> Map.merge(%{
          session_id: context[:session_id],
          session_name: context[:session_name],
          end_user_id: context[:end_user_id],
          call_type: "realtime"
        })

      submit.(fn -> Activity.realtime_started(pending, length(context.attempted_steps) > 1) end)
    end

    finish = fn request_id, usage, status, transcript, timeline, audio, timing ->
      tracked_submit = fn write ->
        submit.(fn ->
          try do
            write.()
          after
            Activity.realtime_finished(router.id, request_id)
          end
        end)
      end

      record_gemini_turn(
        Map.merge(context, %{request_id: request_id, audio: audio, stream_timing: timing}),
        usage,
        status,
        transcript,
        timeline,
        tracked_submit
      )
    end

    {start, finish}
  end

  def gemini_reporter(context, setup) do
    gemini_reporter(Map.put(context, :captured_setup, GeminiLiveSetup.capture(setup)))
  end

  # A setup callback already running during a hot upgrade can still enter here.
  def gemini_reporter(context) do
    submit = ordered_submitter()

    fn usage, status, transcript, timeline ->
      record_gemini_turn(context, usage, status, transcript, timeline, submit)
    end
  end

  defp ordered_submitter do
    {:ok, writer} = RealtimeLogWriter.start()
    &RealtimeLogWriter.submit(writer, &1)
  end

  # Callback retained by sockets that were connected before a hot upgrade.
  def record_response(context, response) do
    record_response(
      context,
      response,
      {%{}, []},
      Ecto.UUID.generate(),
      &BackgroundTask.start/1,
      nil
    )
  end

  defp record_response(context, response, {transcript, flags}, request_id, submit, request_body) do
    summary =
      response
      |> Map.take(["id", "status", "usage", "tool_calls", "tool_results"])
      |> put_transcript(transcript)

    usage = summary["usage"]

    attrs = %{
      request_id: request_id,
      request_body: request_body,
      tools_invoked:
        for(
          %{"name" => name} <- summary["tool_calls"] || [],
          is_binary(name),
          uniq: true,
          do: name
        ),
      truncation_flags: flags,
      prompt_tokens: usage["input_tokens"],
      completion_tokens: usage["output_tokens"],
      total_tokens: usage["total_tokens"],
      cache_read_tokens: get_in(usage, ["input_token_details", "cached_tokens"])
    }

    record_turn(context, summary, :realtime, usage, attrs, submit)
  end

  # Retain the entry point held by sockets opened before the timeline was added.
  def record_gemini_turn(context, usage, status, capture \\ {%{}, []}) do
    record_gemini_turn(context, usage, status, capture, {[], []}, &BackgroundTask.start/1)
  end

  defp record_gemini_turn(
         context,
         usage,
         status,
         {transcript, flags},
         {timeline, timeline_flags},
         submit
       ) do
    {request_body, setup_flags} = Map.get(context, :captured_setup, {nil, []})

    {usage, raw} =
      case usage do
        {:openai, counts, raw} -> {counts, raw}
        _ -> {usage, nil}
      end

    attrs = %{
      request_body: request_body,
      tools_invoked:
        Enum.uniq(
          for %{"type" => "tool_call", "name" => name} <- timeline, is_binary(name), do: name
        ),
      prompt_tokens: usage["promptTokenCount"],
      completion_tokens: usage["responseTokenCount"],
      total_tokens: usage["totalTokenCount"],
      cache_read_tokens: usage["cachedContentTokenCount"],
      truncation_flags: flags ++ timeline_flags ++ setup_flags
    }

    {ended, usage} = if is_map(usage), do: Map.pop(usage, :dodo_ended), else: {nil, usage}
    {result, usage} = if is_map(usage), do: Map.pop(usage, :voice_result), else: {nil, usage}
    context = if result, do: Map.put(context, :voice_result, result), else: context
    summary = put_transcript(%{"status" => status, "usageMetadata" => usage}, transcript)
    summary = if ended, do: Map.put(summary, "dodoEnded", ended), else: summary

    summary =
      if context[:continuity],
        do: Map.put(summary, "continuity", context.continuity),
        else: summary

    # Full-duplex providers can report the final bill after the last spoken turn.
    timeline =
      case {(raw || usage)["boundary"], timeline} do
        {"socket_close", [%{"type" => "turn_completed"} = marker]}
        when map_size(transcript) == 0 ->
          [%{marker | "type" => "session_closed"}]

        _ ->
          timeline
      end

    summary = if timeline == [], do: summary, else: Map.put(summary, "timeline", timeline)

    summary =
      if context[:stream_timing],
        do: Map.put(summary, "stream_timing", context.stream_timing),
        else: summary

    if raw do
      bridge =
        if context.final_model == "gpt-live-1.2",
          do: "gemini_live_to_gpt_live",
          else: "gemini_live_to_openai"

      summary = Map.merge(summary, %{"bridge" => bridge, "usage" => raw})
      format = if context.final_model == "gpt-live-1.2", do: :gpt_live, else: :realtime
      record_turn(context, summary, format, raw, attrs, submit)
    else
      record_turn(context, summary, :gemini_live, usage, attrs, submit)
    end
  end

  defp put_transcript(summary, transcript) when map_size(transcript) == 0, do: summary
  defp put_transcript(summary, transcript), do: Map.put(summary, "transcript", transcript)

  defp update_input_transcript(router_id, request_id, text, flags) do
    update_openai_summary(router_id, request_id, fn summary, prior_flags ->
      transcript = Map.put(summary["transcript"] || %{}, "input", text)

      {put_transcript(summary, transcript),
       Enum.uniq((prior_flags -- ["input_transcript_truncated"]) ++ flags)}
    end)
  end

  defp update_openai_summary(router_id, request_id, update) do
    if log =
         Repo.get_by(RequestLog,
           router_id: router_id,
           request_id: request_id,
           call_type: "realtime",
           final_provider: "openai"
         ) do
      {summary, flags} = update.(Jason.decode!(log.response_body), log.truncation_flags || [])

      log
      |> Ecto.Changeset.change(
        response_body: Jason.encode!(summary),
        truncation_flags: flags
      )
      |> Repo.update!()
    end
  end

  def record_connection_failure(context, [_ | _] = attempts) do
    last = List.last(attempts)

    context =
      Map.merge(context, %{
        final_provider: DodoRouter.Proxy.Realtime.serving_provider(last.provider),
        final_model: last.model,
        attempted_steps: attempts,
        voice_result: %{"outcome" => "error", "usage" => "unavailable"}
      })

    at = DateTime.utc_now()

    BackgroundTask.start(fn ->
      context
      |> attributes(at)
      |> Map.merge(%{status: "error", http_status: last.http_status || 502})
      |> create_log(context)
    end)
  end

  defp record_turn(context, summary, format, usage, attrs, submit) do
    at = DateTime.utc_now()

    status =
      cond do
        summary["status"] == "failed" -> "error"
        length(Map.get(context, :attempted_steps, [])) > 1 -> "fallback"
        true -> "success"
      end

    submit.(fn ->
      model =
        if format != :gpt_live,
          do: Models.get_model_by_id(context.final_provider, context.final_model)

      attrs = if format == :gpt_live, do: backend_tokens(attrs, usage), else: attrs
      cost = AudioCost.estimate(model, format, usage)

      context
      |> attributes(at)
      |> Map.merge(attrs)
      |> Map.merge(%{
        status: status,
        estimated_cost_usd:
          if(
            context[:provider_key_slug] == "openai-codex" and
              context.final_model != "gpt-live-1.2",
            do: Decimal.new(0),
            else: cost
          ),
        list_cost_usd: cost,
        response_body: Jason.encode!(summary)
      })
      |> create_log(context)
    end)
  end

  defp backend_tokens(attrs, %{"backend_tokens" => tokens}) when is_map(tokens) do
    %{
      attrs
      | prompt_tokens: tokens["input_tokens"],
        completion_tokens: tokens["output_tokens"],
        total_tokens: tokens["total_tokens"],
        cache_read_tokens: tokens["cached_tokens"]
    }
  end

  defp backend_tokens(attrs, _), do: attrs

  defp attributes(context, at) do
    attempts = Map.get(context, :attempted_steps, [])

    attempts =
      if result = context[:voice_result] do
        List.update_at(attempts, -1, fn attempt ->
          attempt =
            Map.merge(attempt, %{voice_outcome: result["outcome"], voice_usage: result["usage"]})

          if failure = result["failure"] do
            Map.merge(attempt, %{
              status: "error",
              error: failure["reason"],
              voice_failure: failure
            })
          else
            attempt
          end
        end)
      else
        attempts
      end

    changes =
      Enum.flat_map(attempts, fn attempt ->
        Fidelity.attribute(attempt[:fidelity_changes] || [], attempt.provider, attempt.position)
      end)

    context
    |> Map.take([
      :router_id,
      :final_provider,
      :final_model,
      :request_headers,
      :session_id,
      :session_name,
      :end_user_id,
      :traffic_type
    ])
    |> Map.merge(%{
      request_id: Map.get_lazy(context, :request_id, &Ecto.UUID.generate/0),
      call_type: "realtime",
      attempted_steps: Enum.map(attempts, &Map.delete(&1, :fidelity_changes)),
      fidelity_changes: changes,
      recording_id: recording_id(context, at)
    })
  end

  defp recording_id(%{traffic_type: "playground"}, _at), do: nil
  defp recording_id(context, at), do: Recordings.recording_id_at(context.router_id, at)

  defp create_log(attrs, %{traffic_type: "playground", playground_id: id} = context)
       when is_binary(id) do
    with {:ok, log} <- persist(attrs, context) do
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

  defp create_log(attrs, context), do: persist(attrs, context)

  defp persist(attrs, %{audio: audio}) when not is_nil(audio) do
    {info, clips} = DodoRouter.Proxy.GeminiAudio.finish(audio)
    Logs.create_voice_log(attrs, info, clips)
  end

  defp persist(attrs, _context), do: Logs.create_log(attrs)
end
