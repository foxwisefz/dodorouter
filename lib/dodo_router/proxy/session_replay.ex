defmodule DodoRouter.Proxy.SessionReplay do
  @moduledoc """
  One WebSocket per candidate. Audio deadlines are absolute and independent of
  the application's tool rounds. The socket owner polls for results between
  frames so a slow search cannot pause the recorded listener.
  """
  alias DodoRouter.Proxy.{RealtimeConnection, SessionProtocol, VoiceListener, VoiceTranscript}
  alias DodoRouter.Proxy.{Realtime, VoiceEngine, VoiceGap, GPTLive, GeminiDuplex}
  require Mint.HTTP

  @closed "Voice session disconnected before replay finished."

  # Route reports to the socket owner, including when a different cluster
  # node receives the MCP request. No queued event can rewrite a past decision.
  def playback(id, request) do
    GenServer.call({:global, {__MODULE__, id}}, {:playback, request}, 2000)
  catch
    :exit, _ -> {:error, "No active application playback window. Check get_voice_replay."}
  end

  def run(provider, key, model, setup, clips, tools, policy \\ nil, replay_id \\ nil) do
    protocol = Realtime.protocol(provider, model)
    url = VoiceEngine.endpoint(protocol, model)
    backend = setup["gpt_live_backend"]

    headers =
      if provider == "google",
        do: [{"x-goog-api-key", key}],
        else: [{"authorization", "Bearer " <> key}]

    connection =
      case protocol do
        :duplex -> VoiceEngine.connect_duplex(url, headers, setup)
        :gpt_live -> VoiceEngine.connect_live(url, headers, setup, backend)
        _ -> with {:ok, conn} <- RealtimeConnection.connect(url, headers), do: {:ok, {conn, []}}
      end

    case connection do
      {:ok, {conn, initial_frames}} ->
        try do
          state = initial(provider, clips, tools, policy)

          if policy["playback_source"] == "application" do
            :yes = :global.register_name({__MODULE__, replay_id}, self())
          end

          case protocol do
            kind when kind in [:duplex, :gpt_live] ->
              bridge = VoiceEngine.target(setup, :text, protocol, backend).bridge
              [{:text, :ready} | rest] = initial_frames
              frames(conn, rest, event(:ready, %{state | bridge: bridge}))

            :openai ->
              loop(send_json(conn, %{type: "session.update", session: setup}), state)

            :gemini ->
              case DodoRouter.Proxy.VoiceEngine.setup(conn, model, setup, :text) do
                {:ok, conn, [_ | rest]} -> frames(conn, rest, event(:ready, state))
                _ -> {:error, "Gemini Live rejected continuous replay setup."}
              end
          end
        catch
          {:session_error, message} -> {:error, message}
        after
          if policy["playback_source"] == "application",
            do: :global.unregister_name({__MODULE__, replay_id})

          RealtimeConnection.close(conn)
        end

      _ ->
        {:error, "Could not connect to the voice provider."}
    end
  end

  defp input(clips, policy) when is_map(policy) do
    {pcm, listener, marker} = VoiceListener.start(clips, policy)
    {pcm, listener, [marker]}
  end

  defp input(clips, nil) do
    # Feed silence through gaps so server VAD can end a turn without a commit.
    {pieces, _} =
      Enum.map_reduce(clips, 0, fn clip, pos ->
        pad = clip.offset_ms * 32 - pos
        {[:binary.copy(<<0>>, pad), clip.pcm], pos + pad + byte_size(clip.pcm)}
      end)

    pcm = IO.iodata_to_binary([pieces, :binary.copy(<<0>>, 32_000)])

    markers =
      for clip <- clips,
          do: %{
            "type" => "microphone",
            "offset_ms" => clip.offset_ms,
            "recorded_offset_ms" => Map.get(clip, :recorded_offset_ms, clip.offset_ms),
            "log_id" => clip.log_id,
            "duration_ms" => round(byte_size(clip.pcm) / 32)
          }

    {pcm, nil, markers}
  end

  defp initial(provider, clips, tools, policy) do
    {pcm, listener, markers} = input(clips, policy)

    %{
      policy: policy,
      listener: listener,
      last_input_ms: if(listener, do: listener.from, else: nil),
      delay: if(policy, do: policy["playback_delay_ms"], else: 0),
      provider: provider,
      bridge: nil,
      queued: [],
      tools: tools,
      pcm: pcm,
      sent: 0,
      started: nil,
      deadline: now() + 15_000,
      heartbeat: now() + 60_000,
      ended: nil,
      active: false,
      last_done: nil,
      round: nil,
      rounds: 0,
      transcript: %{},
      usage: [],
      snapshot: nil,
      events: markers,
      audio: [],
      size: 0,
      ttfb: nil,
      speaking: false,
      pending_ms: 0,
      item: nil,
      outbound: []
    }
  end

  defp loop(conn, s) do
    at = now()
    due = if s.started && s.pcm, do: s.started + div(s.sent, 32), else: s.deadline

    due = if s.bridge && s.ended, do: min(due, s.started + div(s.sent, 32)), else: due

    cond do
      at >= s.deadline ->
        fail("Continuous replay timed out.")

      s.round && at >= s.round.expires ->
        fail("Timed out waiting for live tool results.")

      s.ended && !s.round && !s.active && at >= finish_at(s) ->
        finish(final_usage(conn, s))

      s.ended && s.bridge && at >= due ->
        {conn, s} = send_audio(conn, s, <<0::10240>>, <<>>)
        loop(conn, %{s | sent: s.sent + 1280})

      at >= due ->
        case s.pcm do
          "" when not is_nil(s.listener) ->
            {pcm, listener, events} = VoiceListener.decide(s.listener)

            last_input =
              case events do
                [marker, _] -> marker["offset_ms"] + marker["duration_ms"]
                [_] -> s.last_input_ms
              end

            loop(conn, %{
              s
              | pcm: pcm,
                listener: listener,
                last_input_ms: last_input,
                events: events ++ s.events,
                deadline: s.started + div(s.sent + byte_size(pcm), 32) + 65_000
            })

          "" ->
            conn = if s.bridge, do: conn, else: send_all(conn, SessionProtocol.finish(s.provider))
            loop(conn, %{s | pcm: nil, ended: at})

          pcm ->
            n = min(1280, byte_size(pcm))
            <<chunk::binary-size(n), rest::binary>> = pcm
            {conn, s} = send_audio(conn, s, chunk, rest)
            loop(conn, %{s | pcm: rest, sent: s.sent + n})
        end

      s.round && at >= s.round.poll ->
        poll(conn, s, at)

      !s.round && at >= s.heartbeat ->
        s.tools.(:heartbeat)
        loop(conn, %{s | heartbeat: at + 60_000})

      true ->
        wake = min(due, if(s.round, do: s.round.poll, else: s.heartbeat))
        wake = if s.ended && !s.round && !s.active, do: min(wake, finish_at(s)), else: wake
        wait(conn, s, max(0, wake - at))
    end
  end

  # Allow a delayed final generation. A completion from an earlier question
  # is not evidence that the last question has been answered.
  defp finish_at(s) do
    last_input = if s.last_input_ms, do: s.started + s.last_input_ms, else: s.ended - 1000

    if s.last_done && s.last_done >= last_input,
      do: max(s.ended, s.last_done) + 1200,
      else: s.ended + 12_000
  end

  defp wait(%{ref: ref, http: http} = conn, s, timeout) do
    receive do
      {:"$gen_call", from, {:playback, :window}} ->
        window = if s.started, do: VoiceListener.window(s.listener, elapsed(s))
        GenServer.reply(from, window)
        loop(conn, s)

      {:"$gen_call", from, {:playback, {:report, args}}} ->
        result =
          if s.started,
            do: VoiceListener.report(s.listener, args, elapsed(s)),
            else: {:error, "Replay not ready."}

        case result do
          {:ok, listener, event} ->
            GenServer.reply(from, {:ok, event})
            loop(conn, %{s | listener: listener, events: [event | s.events]})

          error ->
            GenServer.reply(from, error)
            loop(conn, s)
        end

      {:timeout, timer, kind} when kind in [:duplex_gap, :gpt_live_gap] ->
        case s.bridge do
          %{timer: ^timer} = bridge ->
            loop(conn, event(:done, %{s | bridge: %{bridge | timer: nil}}))

          _ ->
            loop(conn, s)
        end

      {:realtime_initial_data, ^ref, _} = msg ->
        read(conn, msg, s)

      msg when Mint.HTTP.is_connection_message(http, msg) ->
        read(conn, msg, s)
    after
      timeout -> loop(conn, s)
    end
  end

  defp read(conn, msg, s) do
    case RealtimeConnection.stream(conn, msg) do
      {:ok, next, frames} -> frames(next, frames, s)
      _ -> fail(@closed)
    end
  end

  defp frames(conn, [], s), do: loop(conn, s)
  defp frames(conn, [{:ping, ping} | rest], s), do: frames(write(conn, {:pong, ping}), rest, s)
  defp frames(conn, [{:pong, _} | rest], s), do: frames(conn, rest, s)

  defp frames(conn, [{op, data} | rest], s) when op in [:text, :binary] do
    with {:ok, msg} when is_map(msg) <- Jason.decode(data, strings: :copy) do
      s =
        case msg do
          %{"type" => "response.output_audio.delta", "item_id" => id} = m
          when is_nil(s.item) or id != s.item.id ->
            %{
              s
              | item: %{
                  id: id,
                  index: m["content_index"] || 0,
                  start: max(elapsed(s) + s.delay, s.pending_ms)
                }
            }

          _ ->
            s
        end

      s = provider_events(s, msg)
      frames(send_all(conn, s.outbound), rest, %{s | outbound: []})
    else
      _ -> fail("Invalid voice session frame.")
    end
  end

  defp frames(_, _, _), do: fail(@closed)

  defp provider_events(%{bridge: nil} = s, msg),
    do: Enum.reduce(SessionProtocol.events(s.provider, msg), s, &event/2)

  defp provider_events(s, msg) do
    case VoiceEngine.server(s.bridge, msg) do
      {:ok, bridge, [], messages} ->
        Enum.reduce(messages, %{s | bridge: bridge}, fn m, state ->
          if m["goAway"], do: fail("Full-duplex provider requested reconnection.")
          Enum.reduce(SessionProtocol.events("google", m), state, &event/2)
        end)

      _ ->
        fail("The provider rejected the full-duplex replay.")
    end
  end

  defp send_audio(conn, %{bridge: nil} = s, chunk, rest),
    do: {send_json(conn, SessionProtocol.audio(s.provider, chunk, rest)), s}

  defp send_audio(conn, s, chunk, rest),
    do: bridge_write(conn, s, SessionProtocol.audio("google", chunk, rest))

  defp bridge_write(conn, s, message) do
    case VoiceEngine.client(s.bridge, message) do
      {:ok, next, writes, []} -> {send_all(conn, writes), %{s | bridge: next}}
      _ -> fail("Unsupported audio or mismatched full-duplex tool result.")
    end
  end

  defp final_usage(_, %{bridge: nil} = s), do: s

  defp final_usage(conn, s) do
    usage =
      case VoiceEngine.finalize(conn, s.bridge) do
        %GPTLive{} = live ->
          {_, frame} = GPTLive.boundary(live, "socket_close")
          frame["_openai_usage"]

        %GeminiDuplex{usage: usage} ->
          usage
      end

    %{s | snapshot: usage}
  end

  defp send_all(conn, list), do: Enum.reduce(list, conn, &send_json(&2, &1))
  defp send_json(conn, msg), do: write(conn, {:text, Jason.encode!(msg)})

  defp write(conn, frame) do
    case RealtimeConnection.send_frame(conn, frame) do
      {:ok, next} -> next
      _ -> fail(@closed)
    end
  end

  defp event({:error, reason}, _), do: fail(reason)

  defp event(:ready, %{started: nil} = s) do
    started = now()
    %{s | started: started, deadline: started + div(byte_size(s.pcm), 32) + 65_000}
  end

  defp event(:ready, s), do: s
  defp event(:responding, s), do: %{s | active: true}
  defp event({:usage, usage}, s), do: %{s | snapshot: usage}

  defp event(:done, s) do
    record(%{flush(s) | active: false, last_done: now(), speaking: false}, "turn_completed")
  end

  defp event({:transcript, side, text}, s) do
    %{s | transcript: VoiceTranscript.append(s.transcript, side, text)}
  end

  defp event({:audio, pcm}, s) do
    if s.bridge && VoiceGap.padding?(pcm, s.bridge) do
      # Preserve pauses inside generated audio without advancing the listener's speech meter.
      if s.size == 0 or s.size + byte_size(pcm) > 32 * 1024 * 1024 do
        s
      else
        %{s | audio: [pcm | s.audio], size: s.size + byte_size(pcm)}
      end
    else
      audible(s, pcm)
    end
  end

  defp event(:interrupted, s), do: interrupt(s)
  defp event({:cancel, ids}, s), do: cancel_ids(s, ids)
  defp event({:calls, calls}, s), do: start_calls(s, calls)

  defp audible(s, pcm) do
    if s.size + byte_size(pcm) > 32 * 1024 * 1024,
      do: fail("Voice replay output exceeded 32 MiB.")

    at = elapsed(s)

    s =
      if s.speaking,
        do: s,
        else: record(s, "first_reply_audio", %{"wav_offset_ms" => div(s.size, 48)})

    start = max(s.pending_ms, at + s.delay)
    stop = start + byte_size(pcm) / 48

    %{
      s
      | listener: VoiceListener.audio(s.listener, at, start, stop),
        audio: [pcm | s.audio],
        size: s.size + byte_size(pcm),
        ttfb: s.ttfb || at,
        active: true,
        speaking: true,
        pending_ms: stop
    }
  end

  defp interrupt(s) do
    at = elapsed(s)
    interrupted = s.active || s.round || s.pending_ms > at || s.provider == "google"

    s =
      if interrupted,
        do:
          record(s, "interrupted", %{"estimated_queued_ms" => max(0, round(s.pending_ms - at))}),
        else: record(s, "speech_started")

    # WebSocket clients own playout. Trim unplayed audio from OpenAI history
    # using a real-time simulated sink, never claiming device acknowledgement.
    outbound =
      if s.item && s.pending_ms > at do
        [
          %{
            type: "conversation.item.truncate",
            item_id: s.item.id,
            content_index: s.item.index,
            audio_end_ms: max(0, trunc(at - s.item.start))
          }
        ]
      else
        []
      end

    cancel(%{
      s
      | active: false,
        speaking: false,
        listener: VoiceListener.interrupt(s.listener, at),
        pending_ms: 0,
        item: nil,
        outbound: outbound,
        last_done: nil
    })
  end

  defp cancel_ids(s, ids) do
    if s.round && Enum.any?(s.round.calls, &(&1["id"] in ids)), do: cancel(s), else: s
  end

  defp start_calls(%{bridge: b, round: r} = s, calls) when not is_nil(b) and not is_nil(r) do
    if length(s.queued) >= 128, do: fail("Too many concurrent tool calls.")
    %{s | queued: s.queued ++ calls}
  end

  defp start_calls(s, calls) do
    if s.round, do: fail("Overlapping tool rounds are unsupported.")
    if s.rounds >= 128, do: fail("Voice replay exceeded 128 tool rounds.")

    case s.tools.({:start, calls}) do
      {:ok, id} ->
        round = %{id: id, calls: calls, poll: now() + 100, expires: now() + 30_000}

        Enum.reduce(calls, %{s | round: round, rounds: s.rounds + 1}, fn call, acc ->
          record(acc, "tool_call", Map.take(call, ~w(id name args)))
        end)

      {:error, msg} ->
        fail(msg)
    end
  end

  defp cancel(%{round: nil} = s), do: s

  defp cancel(s) do
    s.tools.(:clear)
    record(%{s | round: nil}, "tool_cancelled", %{"ids" => Enum.map(s.round.calls, & &1["id"])})
  end

  defp poll(conn, s, at) do
    case s.tools.({:poll, s.round.id}) do
      nil ->
        loop(conn, put_in(s.round.poll, at + 100))

      replies ->
        s.tools.(:clear)

        {conn, s} =
          if s.bridge do
            [message] = SessionProtocol.replies("google", replies)
            bridge_write(conn, s, message)
          else
            {send_all(conn, SessionProtocol.replies(s.provider, replies)), s}
          end

        s =
          Enum.reduce(replies, s, fn reply, acc ->
            record(acc, "tool_response", Map.take(reply, ~w(id name)))
          end)

        next = %{
          s
          | round: nil,
            active: is_nil(s.bridge) or not is_nil(s.bridge.timer),
            last_done: nil,
            listener: VoiceListener.results(s.listener, replies)
        }

        next =
          if next.queued == [], do: next, else: start_calls(%{next | queued: []}, next.queued)

        loop(conn, next)
    end
  end

  defp record(s, type, data \\ %{}) do
    entry = Map.merge(data, %{"type" => type, "offset_ms" => elapsed(s)})
    %{s | events: [entry | s.events]}
  end

  defp flush(%{snapshot: nil} = s), do: s
  defp flush(s), do: %{s | usage: [s.snapshot | s.usage], snapshot: nil}

  defp finish(s) do
    {transcript, flags} = VoiceTranscript.finish(s.transcript)
    segments = Enum.reverse(flush(s).usage)

    {:ok,
     %{
       status: if(s.size == 0, do: "no_audio", else: "completed"),
       transcript: transcript,
       truncation_flags: flags,
       timeline: Enum.sort_by(Enum.reverse(s.events), & &1["offset_ms"]),
       ttfb_ms: s.ttfb,
       latency_ms: elapsed(s),
       usage_segments: segments,
       usage: Enum.reduce(segments, %{}, &sum/2),
       capture: capture(s)
     }}
  end

  defp sum(next, acc) do
    Map.merge(acc, next, fn
      _, a, b when is_integer(a) and is_integer(b) -> a + b
      _, a, b when is_map(a) and is_map(b) -> sum(b, a)
      _, a, b when is_list(a) and is_list(b) -> a ++ b
      _, _, b -> b
    end)
  end

  defp capture(%{size: 0}), do: {%{}, []}

  defp capture(s) do
    size = s.size

    header =
      <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        24000::little-32, 48000::little-32, 2::little-16, 16::little-16, "data", size::little-32>>

    wav = IO.iodata_to_binary([header | Enum.reverse(s.audio)])

    {%{"output" => "saved"},
     [
       %{
         side: "output",
         wav: wav,
         duration_ms: round(size / 48),
         started_at_ms: System.system_time(:millisecond) - elapsed(s) + s.ttfb
       }
     ]}
  end

  defp elapsed(s), do: now() - s.started
  defp now, do: System.monotonic_time(:millisecond)
  defp fail(reason), do: throw({:session_error, reason})
end
