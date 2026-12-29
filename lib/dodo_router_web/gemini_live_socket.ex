defmodule DodoRouterWeb.GeminiLiveSocket do
  @moduledoc false
  @behaviour WebSock

  alias DodoRouter.Proxy.{
    GPTLive,
    GeminiAudio,
    GeminiDuplex,
    GeminiLiveTimeline,
    RealtimeConnection,
    VoiceTranscript
  }

  alias DodoRouterWeb.{GeminiLiveResumption, GeminiStreamTiming, RealtimeRelay}
  alias DodoRouterWeb.LiveBridgeSocket
  require Logger

  @setup_timeout 10_000

  @impl true
  def init(initial), do: {:ok, initial}

  # A successful HTTP upgrade only opens Google's transport. The configured
  # model can still reject setup. Keep each attempt private until setupComplete.
  def setup(upstream, model, setup, opcode) do
    model = "models/" <> String.trim_leading(model, "models/")
    payload = Jason.encode!(%{"setup" => Map.put(setup, "model", model)})
    deadline = System.monotonic_time(:millisecond) + @setup_timeout

    with {:ok, upstream} <- RealtimeConnection.send_frame(upstream, {opcode, payload}),
         {:ok, _, _} = accepted <- await_setup(upstream, deadline) do
      accepted
    else
      _ ->
        RealtimeConnection.close(upstream)
        {:error, :setup_rejected}
    end
  end

  defp await_setup(upstream, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, upstream, frames} <- RealtimeConnection.recv(upstream, remaining) do
      accept_setup(frames, upstream, deadline)
    end
  end

  defp accept_setup([], upstream, deadline), do: await_setup(upstream, deadline)

  defp accept_setup([{:ping, ping} | rest], upstream, deadline) do
    with {:ok, upstream} <- RealtimeConnection.send_frame(upstream, {:pong, ping}) do
      accept_setup(rest, upstream, deadline)
    end
  end

  defp accept_setup([{:pong, _} | rest], upstream, deadline),
    do: accept_setup(rest, upstream, deadline)

  defp accept_setup([{opcode, data} | _] = frames, upstream, _) when opcode in [:text, :binary] do
    case Jason.decode(data) do
      {:ok, %{"setupComplete" => ack}} when is_map(ack) -> {:ok, upstream, frames}
      {:ok, %{"setup_complete" => ack}} when is_map(ack) -> {:ok, upstream, frames}
      _ -> :error
    end
  end

  defp accept_setup(_, _, _), do: :error

  @impl true
  def handle_in(_frame, nil), do: {:ok, nil}

  def handle_in({data, opcode: opcode}, %{connect: connect, router_id: router_id} = initial) do
    with {:ok, %{"setup" => setup} = msg} when is_map(setup) and map_size(msg) == 1 <-
           Jason.decode(data),
         {:ok, setup, resume_target} <- GeminiLiveResumption.unwrap(setup, router_id),
         {:ok, upstream, frames, on_turn, target} <- connect.(setup, opcode, resume_target) do
      state = %{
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

  def handle_in({data, opcode: opcode}, state) do
    state = GeminiStreamTiming.flush(state)

    case Jason.decode(data) do
      {:ok, %{"setup" => _}} ->
        {:stop, :normal, {1008, "Gemini Live setup has already completed."}, state}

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
    RealtimeRelay.handle_info(message, GeminiStreamTiming.begin_batch(state), &on_data/2)
    |> GeminiStreamTiming.dispatch()
  end

  def handle_info(message, state), do: RealtimeRelay.handle_info(message, state, &on_data/2)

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

  defp on_data({_, data}, %{target: %{bridge: _}} = state) do
    with {:ok, state, messages} <- LiveBridgeSocket.server(state, data) do
      emit(messages, state)
    end
  end

  defp on_data({opcode, data} = frame, state) do
    if observe?(data, state) do
      at = GeminiLiveTimeline.clock()

      with {:ok, message} when is_map(message) <- Jason.decode(data) do
        state = observe_turn(message, state, at, byte_size(data))
        update = Map.take(message, ["sessionResumptionUpdate", "session_resumption_update"])

        if map_size(update) == 0 do
          {:ok, frame, state}
        else
          secured =
            Map.new(update, fn {k, v} ->
              {k, GeminiLiveResumption.wrap(v, state.router_id, state.target)}
            end)

          {:ok, {opcode, Jason.encode!(Map.merge(message, secured))}, state}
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
        {{state.target.opcode, data}, state}
      end)

    {:emit, frames, state}
  end

  # Live sockets can cross a code upgrade before their first new observation.
  defp timeline(state), do: Map.get(state, :timeline, %GeminiLiveTimeline{})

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
      |> GeminiLiveTimeline.received(content, input, output, at)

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
      usage = if raw, do: {:openai, usage, raw}, else: normalize_keys(usage)
      status = if interrupted, do: "interrupted", else: "completed"

      state =
        case report_turn(state, usage, status, transcript, timeline, at) do
          %GeminiStreamTiming{} = timing -> %{state | timing: timing}
          _ -> state
        end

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

  @impl true
  def terminate(reason, %{target: %{bridge: %GeminiDuplex{}}} = state) do
    state = GeminiStreamTiming.flush(state)
    live = LiveBridgeSocket.finalize(state.upstream, state.target.bridge)

    if state[:request_id] do
      {_, frame} = GeminiDuplex.boundary(live, "socket_close")
      observe_turn(frame, Map.delete(state, :timing), GeminiLiveTimeline.clock(), 0)
    end

    RealtimeRelay.terminate(reason, state)
  end

  def terminate(reason, %{target: %{bridge: %GPTLive{}}} = state) do
    state = GeminiStreamTiming.flush(state)
    live = LiveBridgeSocket.finalize(state.upstream, state.target.bridge)

    if state[:request_id] || live.seconds > live.reported || map_size(live.tokens) > 0 do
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

  def terminate(reason, state),
    do: RealtimeRelay.terminate(reason, GeminiStreamTiming.flush(state))
end
