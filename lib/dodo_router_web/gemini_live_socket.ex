defmodule DodoRouterWeb.GeminiLiveSocket do
  @moduledoc false
  @behaviour WebSock

  alias DodoRouter.Proxy.{
    GPTLive,
    GeminiAudio,
    GeminiDuplex,
    GeminiLiveTimeline,
    VoiceDiagnostics,
    VoiceEngine,
    VoiceGap,
    VoiceTranscript
  }

  alias DodoRouterWeb.{GeminiLiveResumption, GeminiStreamTiming, RealtimeRelay}
  alias DodoRouterWeb.{LiveBridgeSocket, VoiceContinuity}
  require Logger

  defdelegate setup(upstream, model, setup, opcode), to: VoiceEngine

  @impl true
  def init(initial), do: {:ok, initial}

  @impl true
  def handle_in(_frame, nil), do: {:ok, nil}

  def handle_in({data, opcode: opcode}, %{connect: connect, router_id: router_id} = initial) do
    with {:ok, %{"setup" => setup} = msg} when is_map(setup) and map_size(msg) == 1 <-
           Jason.decode(data),
         {:ok, setup, resume_target} <- GeminiLiveResumption.unwrap(setup, router_id),
         {:ok, upstream, frames, on_turn, target} <- connect.(setup, opcode, resume_target) do
      {continuity, target} =
        if is_map(target), do: Map.pop(target, :continuity), else: {nil, target}

      state = %{
        continuity: continuity,
        continuity_update: VoiceContinuity.ready(continuity),
        upstream: upstream,
        router_id: router_id,
        target: target,
        on_turn: on_turn,
        audio: initial[:audio],
        usage: nil,
        interrupted: false
      }

      case {initial[:timing], on_turn} do
        {%GeminiStreamTiming{} = timing, {_, finish}} when is_function(finish, 7) ->
          state = GeminiStreamTiming.begin_batch(Map.put(state, :timing, timing))
          RealtimeRelay.relay(frames, state, &on_data/2) |> GeminiStreamTiming.dispatch()

        _ ->
          RealtimeRelay.relay(frames, state, &on_data/2)
      end
    else
      {:error, :invalid_checkpoint} ->
        {:stop, :normal,
         {1008,
          "Use the same session and user with a valid transcript checkpoint. Omit native handles when restoring."},
         nil}

      {:error, :backend_required} ->
        {:stop, :normal,
         {1008, "Set a GPT-Live tool backend in Edit route or omit function declarations."}, nil}

      {:error, :unsupported_setup} ->
        {:stop, :normal, {1008, "Unsupported Live setup for the selected model."}, nil}

      {:error, :upstream_unavailable} ->
        {:stop, :normal, {1011, "Gemini Live setup failed."}, nil}

      reason when reason in [:error, {:error, :resume_failed}] ->
        message = "Invalid Gemini Live resumption handle."

        if initial[:bridge_first] || reason == {:error, :resume_failed} do
          error =
            Jason.encode!(%{error: %{code: 400, status: "INVALID_ARGUMENT", message: message}})

          {:stop, :normal, {1008, message}, [{opcode, error}], nil}
        else
          {:stop, :normal, {1008, message}, nil}
        end

      _ ->
        {:stop, :normal, {1008, "Send one Gemini Live setup message first."}, nil}
    end
  end

  def handle_in(_, %{end_deadline: _} = state), do: {:ok, state}

  def handle_in({data, opcode: opcode}, state) do
    state = GeminiStreamTiming.flush(state)

    case Jason.decode(data) do
      {:ok, %{"setup" => _}} ->
        {:stop, :normal, {1008, "Gemini Live setup has already completed."}, state}

      {:ok, %{"dodoEnd" => true} = msg} when map_size(msg) == 1 and is_map(state.target) ->
        end_session(%{state | target: Map.delete(state.target, :duplex_resume)})

      {:ok, msg} when is_map(msg) ->
        if match?(%{target: %{bridge: _}}, state) do
          bridge_input(state, msg)
        else
          with {:ok, state} <- RealtimeRelay.forward({opcode, data}, state) do
            {:ok, forwarded(state, msg)}
          end
        end

      _ ->
        {:stop, :normal, {1007, "Expected a Gemini Live JSON message."}, state}
    end
  end

  # Keep the downstream socket open while the provider flushes audio and usage.
  defp end_session(%{target: %{bridge: bridge}} = state)
       when is_struct(bridge, GPTLive) or is_struct(bridge, GeminiDuplex) do
    timeout = 3000
    state = Map.put(state, :end_deadline, System.monotonic_time(:millisecond) + timeout)

    case RealtimeRelay.forward(VoiceEngine.end_frame(bridge), state) do
      {:ok, state} ->
        Process.send_after(self(), :voice_end_timeout, timeout)
        {:ok, state}

      {:stop, :normal, code, state} ->
        ended(%{state | end_deadline: 0}, [], code, "error")
    end
  end

  defp end_session(state), do: {:stop, :normal, {1000, "Ended"}, state}

  defp forwarded(state, msg) do
    state = if client_turn_frame?(msg), do: start_turn(state), else: state
    timeline = GeminiLiveTimeline.forwarded(timeline(state), msg)
    audio = GeminiAudio.forwarded(state[:audio], msg)
    Map.merge(state, %{timeline: timeline, audio: audio})
  end

  defp bridge_input(state, msg) do
    state = GeminiStreamTiming.begin_batch(state)

    case LiveBridgeSocket.client(state, msg) do
      {:ok, state, messages} ->
        # Tool results belong to the current turn, including silent completions.
        # Other client input may first cancel an older turn.
        tool? = is_map(msg["toolResponse"] || msg["tool_response"])
        state = if tool?, do: forwarded(state, msg), else: state
        {:emit, frames, state} = emit(messages, state)
        state = if tool?, do: state, else: forwarded(state, msg)

        case frames do
          [] -> {:ok, state}
          _ -> GeminiStreamTiming.dispatch({:push, frames, state})
        end

      :ignored ->
        {:ok, state}

      :error ->
        {:stop, :normal, {1008, "Unsupported Live input for the selected model."}, state}

      stop ->
        stop
    end
  end

  defp client_turn_frame?(msg) do
    Enum.any?(
      ~w(clientContent client_content realtimeInput realtime_input toolResponse tool_response),
      fn key ->
        is_map(msg[key]) and map_size(msg[key]) > 0
      end
    )
  end

  defp start_turn(%{request_id: id} = state) when is_binary(id), do: state

  defp start_turn(%{on_turn: {start, _finish}} = state) do
    id = Ecto.UUID.generate()
    start.(id)
    Map.put(state, :request_id, id)
  end

  defp start_turn(state), do: state

  @impl true
  def handle_info(_message, nil), do: {:ok, nil}
  def handle_info(_message, %{connect: _} = state), do: {:ok, state}
  def handle_info(:flush_gemini_timing, state), do: {:ok, GeminiStreamTiming.flush(state)}

  def handle_info(:voice_end_timeout, %{end_deadline: _} = state),
    do: ended(state, [], {1011, "Voice provider did not confirm session end."}, "timeout")

  def handle_info({:timeout, ref, kind}, %{target: %{bridge: %{timer: ref} = live}} = state)
      when kind in [:gpt_live_gap, :duplex_gap] and is_reference(ref) do
    state = GeminiStreamTiming.begin_batch(state)
    {live, frame} = live.__struct__.boundary(live, "output_gap")
    {:emit, frames, state} = emit([frame], put_in(state.target.bridge, live))
    GeminiStreamTiming.dispatch({:push, frames, state})
  end

  def handle_info({:timeout, _, kind}, state) when kind in [:gpt_live_gap, :duplex_gap],
    do: {:ok, state}

  def handle_info(message, %{timing: _} = state) do
    relay(message, GeminiStreamTiming.begin_batch(state))
    |> GeminiStreamTiming.dispatch()
  end

  def handle_info(message, state), do: relay(message, state)

  defp relay(message, state) do
    case RealtimeRelay.handle_info(message, state, &on_data/2) do
      {:ok, %{end_deadline: _, target: %{bridge: %{closed: true}}} = done} ->
        ended(done, [], {1000, "Ended"}, "unconfirmed")

      {:push, frames, %{end_deadline: _, target: %{bridge: %{closed: true}}} = done} ->
        ended(done, frames, {1000, "Ended"}, "unconfirmed")

      {:stop, :normal, code, frames, %{end_deadline: _} = done} ->
        ended(done, frames, code, close_outcome(code))

      {:stop, :normal, code, %{end_deadline: _} = done} ->
        ended(done, [], code, close_outcome(code))

      result ->
        result
    end
  end

  defp close_outcome({1000, _}), do: "unconfirmed"
  defp close_outcome(_), do: "error"

  # A clean WebSocket close alone cannot confirm the provider completed the session.
  defp ended(state, frames, code, fallback) do
    %{bridge: bridge, opcode: opcode} = state.target

    state =
      if fallback == "timeout",
        do: Map.put_new(state, :voice_failure, VoiceDiagnostics.failure("shutdown", "timeout")),
        else: state

    result = terminal_result(state, bridge, fallback)

    event = {opcode, Jason.encode!(%{"dodoEnded" => result})}
    {:stop, :normal, code, frames ++ [event], Map.put(state, :end_result, result)}
  end

  defp terminal_result(state, bridge, fallback) do
    result =
      Map.get(bridge, :end_result) ||
        %{"outcome" => fallback, "usage" => bridge.__struct__.usage_status(bridge)}

    case state[:voice_failure] do
      nil -> result
      %{"reason" => "timeout"} -> %{result | "outcome" => "timeout"}
      _ -> %{result | "outcome" => "error"}
    end
  end

  # Pre-upgrade sockets without timing still skip unobserved audio chunks.
  @observed_fields [
    "toolCall",
    "tool_call",
    "usageMetadata",
    "usage_metadata",
    "interactionStatus",
    "interaction_status",
    "turnComplete",
    "turn_complete",
    "interrupted",
    "inputTranscription",
    "input_transcription",
    "outputTranscription",
    "output_transcription",
    "sessionResumptionUpdate",
    "session_resumption_update",
    "\\"
  ]
  defp observe?(_data, %{timing: _}), do: true

  defp observe?(data, state) do
    observe_audio? =
      (!timeline(state).audio? or GeminiAudio.observing_output?(state[:audio])) and
        String.contains?(data, ["inlineData", "inline_data"])

    observe_start? =
      is_nil(Map.get(state, :request_id)) and
        String.contains?(data, ["serverContent", "server_content"])

    observe_start? or observe_audio? or String.contains?(data, @observed_fields)
  end

  defp on_data({_, {:duplex, id, status}}, %{target: %{duplex_resume: resume}} = state) do
    update =
      GeminiLiveResumption.wrap(
        %{"newHandle" => id, "resumable" => true},
        state.router_id,
        resume
      )

    emit(
      [
        %{"setupComplete" => %{}, "dodoContinuity" => %{"status" => status}},
        %{"sessionResumptionUpdate" => update}
      ],
      state
    )
  end

  defp on_data({_, data}, %{target: %{bridge: _}} = state) do
    with {:ok, state, messages} <- LiveBridgeSocket.server(state, data) do
      emit(messages, state)
    end
  end

  defp on_data({opcode, data} = frame, state) do
    if state[:continuity_update] || observe?(data, state) do
      at = GeminiLiveTimeline.clock()

      with {:ok, message} when is_map(message) <- Jason.decode(data) do
        state = observe_turn(message, state, at, byte_size(data))
        update = Map.take(message, ["sessionResumptionUpdate", "session_resumption_update"])

        if map_size(update) == 0 and is_nil(state[:continuity_update]) do
          {:ok, frame, state}
        else
          secured =
            Map.new(update, fn {k, v} ->
              {k, GeminiLiveResumption.wrap(v, state.router_id, state.target)}
            end)

          {message, state} = attach_update(Map.merge(message, secured), state)
          {:ok, {opcode, Jason.encode!(message)}, state}
        end
      else
        _ -> :error
      end
    else
      {:ok, frame, state}
    end
  end

  defp emit(messages, state) do
    {frames, state} =
      Enum.map_reduce(messages, state, fn message, state ->
        {usage, wire} = Map.pop(message, "_openai_usage")
        data = Jason.encode!(wire)
        state = observe_turn(wire, state, GeminiLiveTimeline.clock(), byte_size(data), usage)

        if state[:continuity_update] do
          {wire, state} = attach_update(wire, state)
          {{state.target.opcode, Jason.encode!(wire)}, state}
        else
          {{state.target.opcode, data}, state}
        end
      end)

    {:emit, frames, state}
  end

  defp attach_update(message, state) do
    case Map.pop(state, :continuity_update) do
      {nil, state} -> {message, state}
      {update, state} -> {Map.put(message, "dodoContinuity", update), state}
    end
  end

  # Live sockets can cross a code upgrade before their first new observation.
  defp timeline(state), do: Map.get(state, :timeline, %GeminiLiveTimeline{})

  # Keep all bytes in recordings and frame timing. Only suppress the first
  # reply marker while the full-duplex output is still padding.
  defp marker_content(
         %{target: %{bridge: bridge}},
         %{audio?: false},
         %{"modelTurn" => %{"parts" => [%{"inlineData" => %{"data" => data}}]}} = content
       )
       when is_struct(bridge, GeminiDuplex) or is_struct(bridge, GPTLive) do
    if VoiceGap.padding?(Base.decode64!(data, padding: false), bridge),
      do: Map.delete(content, "modelTurn"),
      else: content
  end

  defp marker_content(_, _, content), do: content

  defp observe_turn(message, state, at, bytes, raw \\ nil) do
    usage = message["usageMetadata"] || message["usage_metadata"]
    usage = if is_map(usage), do: usage, else: state.usage
    content = message["serverContent"] || message["server_content"]
    content = if is_map(content), do: content, else: %{}
    output = transcript_text(content["outputTranscription"] || content["output_transcription"])

    {timeline, complete?, output} =
      GeminiLiveTimeline.interaction(timeline(state), content, output)

    state =
      if !complete? and
           (map_size(content) > 0 or is_map(message["toolCall"] || message["tool_call"])),
         do: start_turn(state),
         else: state

    interrupted = state.interrupted or content["interrupted"] == true
    input = transcript_text(content["inputTranscription"] || content["input_transcription"])

    transcript =
      Map.get(state, :transcript, %{})
      |> VoiceTranscript.append("input", input)
      |> VoiceTranscript.append("output", output)

    timeline =
      timeline
      |> GeminiLiveTimeline.received_tools(message, at)
      |> GeminiLiveTimeline.received(marker_content(state, timeline, content), input, output, at)

    state = Map.put(state, :audio, GeminiAudio.received(state[:audio], content))

    state =
      cond do
        !state[:timing] ->
          state

        state[:request_id] || complete? ->
          %{state | timing: GeminiStreamTiming.frame(state.timing, content, bytes, complete?)}

        true ->
          %{state | timing: GeminiStreamTiming.skip(state.timing)}
      end

    if complete? do
      usage = if raw, do: usage, else: normalize_keys(usage)

      usage =
        if state[:end_result], do: Map.put(usage, :dodo_ended, state.end_result), else: usage

      usage =
        if state[:voice_result],
          do: Map.put(usage || %{}, :voice_result, state.voice_result),
          else: usage

      usage = if raw, do: {:openai, usage, raw}, else: usage

      status =
        case state[:voice_result] || state[:end_result] do
          %{"outcome" => outcome} when outcome in ["error", "timeout"] -> "failed"
          %{"outcome" => outcome} when outcome in ["cancelled", "unconfirmed"] -> outcome
          _ -> if interrupted, do: "interrupted", else: "completed"
        end

      state =
        case report_turn(state, usage, status, transcript, timeline, at) do
          %GeminiStreamTiming{} = timing -> %{state | timing: timing}
          _ -> state
        end

      state = VoiceContinuity.capture(state, transcript, interrupted or status == "failed")

      Map.merge(state, %{
        request_id: nil,
        audio: GeminiAudio.reset(state.audio),
        usage: nil,
        interrupted: false,
        transcript: %{},
        timeline: %GeminiLiveTimeline{}
      })
    else
      Map.merge(state, %{
        usage: usage,
        interrupted: interrupted,
        transcript: transcript,
        timeline: timeline
      })
    end
  end

  defp report_turn(%{on_turn: on_turn} = state, usage, status, transcript, timeline, at) do
    # Before a hot upgrade a socket may have a usage-only or transcript-only reporter.
    cond do
      is_tuple(on_turn) ->
        {_start, finish} = on_turn

        id = Map.get(state, :request_id) || Ecto.UUID.generate()
        text = VoiceTranscript.finish(transcript)
        events = GeminiLiveTimeline.finish(timeline, at)

        audio = state[:audio]

        cond do
          is_function(finish, 7) ->
            report = fn timing -> finish.(id, usage, status, text, events, audio, timing) end

            if state[:timing],
              do: GeminiStreamTiming.finish(state.timing, report),
              else: report.(nil)

          is_function(finish, 6) ->
            finish.(id, usage, status, text, events, audio)

          true ->
            finish.(id, usage, status, text, events)
        end

      is_function(on_turn, 2) ->
        on_turn.(usage, status)

      is_function(on_turn, 3) ->
        on_turn.(usage, status, VoiceTranscript.finish(transcript))

      true ->
        on_turn.(
          usage,
          status,
          VoiceTranscript.finish(transcript),
          GeminiLiveTimeline.finish(timeline, at)
        )
    end
  catch
    _kind, _reason -> Logger.warning("Could not record Gemini Live turn")
  end

  defp transcript_text(%{"text" => text}), do: text
  defp transcript_text(_), do: nil

  defp normalize_keys(map) when is_map(map) do
    Map.new(map, fn {key, value} ->
      {Regex.replace(~r/_([a-z])/, key, fn _, char -> String.upcase(char) end),
       normalize_keys(value)}
    end)
  end

  defp normalize_keys(list) when is_list(list), do: Enum.map(list, &normalize_keys/1)
  defp normalize_keys(value), do: value

  # A caller may disconnect before the provider acknowledges dodoEnd.
  # Wait only for the remaining grace period without sending another end.
  defp final_bridge(%{end_deadline: deadline} = state),
    do: VoiceEngine.drain_usage(state.upstream, state.target.bridge, deadline)

  defp final_bridge(state),
    do: VoiceEngine.finalize_with_diagnostics(state.upstream, state.target.bridge)

  # A receipt collected in terminate/2 proves usage, not successful delivery.
  # Keep dodoEnded reserved for explicit client shutdown.
  defp record_end(state, {live, failure}) do
    state = if failure, do: Map.put_new(state, :voice_failure, failure), else: state
    result = terminal_result(state, live, "unconfirmed")

    result =
      cond do
        state[:end_result] -> %{result | "outcome" => state.end_result["outcome"]}
        state[:end_deadline] || state.target.bridge.closed -> result
        result["outcome"] == "completed" -> %{result | "outcome" => "unconfirmed"}
        true -> result
      end

    state = if state[:end_deadline], do: Map.put_new(state, :end_result, result), else: state
    state = Map.put(state, :voice_result, Map.put(result, "failure", state[:voice_failure]))
    {state, live}
  end

  @impl true
  def terminate(reason, %{target: %{bridge: %GeminiDuplex{}}} = state) do
    state = GeminiStreamTiming.flush(state)

    receipt =
      if state.target[:duplex_resume] do
        DodoRouter.Proxy.RealtimeConnection.send_frame(
          state.upstream,
          {:text, Jason.encode!(%{event_type: "interaction.disconnect"})}
        )

        {state.target.bridge, nil}
      else
        final_bridge(state)
      end

    {state, live} = record_end(state, receipt)

    if state[:voice_failure] || state[:end_result] || state[:request_id] ||
         (live.closed and is_map(live.usage)) do
      {_, frame} = GeminiDuplex.boundary(live, "socket_close")
      observe_turn(frame, Map.delete(state, :timing), GeminiLiveTimeline.clock(), 0)
    end

    RealtimeRelay.terminate(reason, state)
  end

  def terminate(reason, %{target: %{bridge: %GPTLive{}}} = state) do
    state = GeminiStreamTiming.flush(state)
    {state, live} = record_end(state, final_bridge(state))

    if state[:voice_failure] || state[:end_result] || state[:request_id] ||
         live.seconds > live.reported ||
         map_size(live.tokens) > 0 do
      {_, frame} = GPTLive.boundary(live, "socket_close")
      # This is a log boundary only. Do not report a dispatch to a closed client.
      observe_turn(
        frame,
        Map.delete(state, :timing),
        GeminiLiveTimeline.clock(),
        0,
        frame["_openai_usage"]
      )
    end

    RealtimeRelay.terminate(reason, state)
  end

  def terminate(reason, %{voice_failure: failure} = state) do
    state = GeminiStreamTiming.flush(state)
    result = %{"outcome" => "error", "usage" => "unavailable", "failure" => failure}
    state = state |> Map.delete(:timing) |> Map.put(:voice_result, result)

    observe_turn(
      %{"serverContent" => %{"turnComplete" => true}},
      state,
      GeminiLiveTimeline.clock(),
      0
    )

    RealtimeRelay.terminate(reason, state)
  end

  def terminate(reason, state),
    do: RealtimeRelay.terminate(reason, GeminiStreamTiming.flush(state))
end
