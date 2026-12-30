defmodule DodoRouter.Proxy.VoiceEngine do
  @moduledoc "Shared provider endpoints, setup handshakes, live transitions and final usage collection."
  alias DodoRouter.Proxy.{
    Fidelity,
    GeminiDuplex,
    GPTLive,
    LiveBridge,
    RealtimeConnection,
    VoiceDiagnostics
  }

  @setup_timeout 10_000

  def endpoint(:gemini, _),
    do:
      Application.get_env(
        :dodo_router,
        :gemini_live_url,
        "wss://generativelanguage.googleapis.com/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
      )

  def endpoint(:openai, model),
    do:
      Application.get_env(:dodo_router, :openai_realtime_url, "wss://api.openai.com/v1/realtime") <>
        "?" <> URI.encode_query(%{"model" => model})

  def endpoint(:duplex, _),
    do:
      Application.get_env(
        :dodo_router,
        :duplex_url,
        "wss://generativelanguage.googleapis.com/v1beta/interactions/live"
      )

  def endpoint(:gpt_live, _),
    do: Application.get_env(:dodo_router, :gpt_live_url, "wss://api.openai.com/v1/live/sessions")

  def client(bridge, message), do: bridge.__struct__.client(bridge, message)
  def server(bridge, event), do: bridge.__struct__.server(bridge, event)

  # A successful HTTP upgrade only opens Google's transport. The configured
  # model can still reject setup. Keep each attempt private until setupComplete.
  def setup(upstream, model, setup, opcode) do
    model = "models/" <> String.trim_leading(model, "models/")
    payload = Jason.encode!(%{"setup" => Map.put(setup, "model", model)})
    deadline = System.monotonic_time(:millisecond) + @setup_timeout

    with {:ok, upstream} <- write_setup(upstream, {opcode, payload}),
         {:ok, _, _} = accepted <- await_setup(upstream, deadline) do
      accepted
    else
      error ->
        RealtimeConnection.close(upstream)
        error
    end
  end

  defp write_setup(upstream, frame) do
    case RealtimeConnection.send_frame(upstream, frame) do
      :error -> {:error, VoiceDiagnostics.failure("setup_write", "write_failed")}
      ok -> ok
    end
  end

  defp read_setup(conn, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    case if(remaining > 0, do: RealtimeConnection.recv(conn, remaining), else: :timeout) do
      {:ok, _, _} = ok -> ok
      :timeout -> {:error, VoiceDiagnostics.failure("provider_ack", "timeout")}
      _ -> {:error, VoiceDiagnostics.failure("provider_ack", "read_failed")}
    end
  end

  defp rejected({:ok, event}), do: {:error, VoiceDiagnostics.event("provider_ack", event)}

  defp rejected([{:close, code, _} | _]),
    do: {:error, VoiceDiagnostics.closed("provider_ack", code)}

  defp rejected(_), do: {:error, VoiceDiagnostics.failure("provider_ack", "invalid_frame")}

  defp await_setup(upstream, deadline) do
    with {:ok, upstream, frames} <- read_setup(upstream, deadline) do
      accept_setup(frames, upstream, deadline)
    end
  end

  defp accept_setup([], upstream, deadline), do: await_setup(upstream, deadline)

  defp accept_setup([{:ping, ping} | rest], upstream, deadline) do
    with {:ok, upstream} <- write_setup(upstream, {:pong, ping}) do
      accept_setup(rest, upstream, deadline)
    end
  end

  defp accept_setup([{:pong, _} | rest], upstream, deadline),
    do: accept_setup(rest, upstream, deadline)

  defp accept_setup([{opcode, data} | _] = frames, upstream, _) when opcode in [:text, :binary] do
    case Jason.decode(data) do
      {:ok, %{"setupComplete" => ack}} when is_map(ack) -> {:ok, upstream, frames}
      {:ok, %{"setup_complete" => ack}} when is_map(ack) -> {:ok, upstream, frames}
      other -> rejected(other)
    end
  end

  defp accept_setup(frames, _, _), do: rejected(frames)

  def target(session, opcode, :duplex, _),
    do: %{bridge: GeminiDuplex.new(session), opcode: opcode}

  def target(session, opcode, :gpt_live, backend),
    do: %{bridge: GPTLive.new(session, backend), opcode: opcode}

  def target(session, opcode, :openai, _), do: %{bridge: LiveBridge.new(session), opcode: opcode}

  def connect_duplex(url, headers, session),
    do: connect_duplex(url, headers, session, [], nil, false)

  def connect_duplex(url, headers, _, [], id, true) when is_binary(id) do
    handshake(
      url,
      headers,
      %{"event_type" => "interaction.connect", "id" => id},
      {"interaction.connected", id}
    )
  end

  def connect_duplex(_, _, %{"tool_choice" => "required"}, _, _, _),
    do: {:error, :unsupported_setup}

  def connect_duplex(url, headers, session, history, nil, detach) do
    Fidelity.record_body_rewrite(
      "setup",
      "Gemini Live Interactions Duplex. Continuous 16 kHz input, default voice and automatic speech timing. Turn ends are estimated."
    )

    config = GeminiDuplex.setup(session)

    config =
      if history == [],
        do: config,
        else: Map.merge(config, %{"input_mode" => "silent", "input" => history_text(history)})

    ack = if detach, do: {"interaction.created", nil}, else: "interaction.created"
    handshake(url, headers, config, ack)
  end

  defp history_text(turns) do
    Enum.map_join(turns, "\n", fn %{"role" => role, "parts" => [%{"text" => text}]} ->
      role <> ": " <> text
    end)
  end

  def seed({:ok, {conn, frames}}, _, []), do: {:ok, {conn, frames}}

  def seed({:ok, {conn, frames}}, protocol, history) do
    writes =
      case protocol do
        :gemini ->
          [%{clientContent: %{turns: history, turnComplete: true}}]

        :openai ->
          for item <- DodoRouter.Traces.OpenAIVoiceConfig.history(history),
              do: %{type: "conversation.item.create", item: item}

        :gpt_live ->
          history_text(history)
          |> String.codepoints()
          |> Enum.chunk_every(100)
          |> Enum.map(fn chunk ->
            %{type: "session.thinking.append", delegation_id: nil, content: Enum.join(chunk)}
          end)
      end

    Enum.reduce_while(writes, {:ok, {conn, frames}}, fn msg, {:ok, {active, _}} ->
      case write_setup(active, {:text, Jason.encode!(msg)}) do
        {:ok, next} ->
          {:cont, {:ok, {next, frames}}}

        error ->
          RealtimeConnection.close(active)
          {:halt, error}
      end
    end)
  end

  def seed(error, _, _), do: error

  def connect_live(url, headers, session, backend) do
    with {:ok, config} <- GPTLive.setup(session, backend) do
      Fidelity.record_body_rewrite(
        "setup",
        "Gemini Live to GPT-Live 1.2, Marin, continuous 24 kHz PCM. Turn boundaries inferred from output gaps. Gemini VAD settings do not transfer."
      )

      handshake(url, headers, config, "session.start", "session.started")
    end
  end

  def connect(url, headers, session) do
    voice = session["audio"]["output"]["voice"]

    Fidelity.record_body_rewrite(
      "setup",
      "Gemini Live to OpenAI Realtime, voice #{voice}, 24 kHz PCM. Google-specific generation and compression settings do not transfer."
    )

    handshake(url, headers, session, "session.update", "session.updated")
  end

  defp handshake(url, headers, session, command, ack) do
    handshake(url, headers, %{"type" => command, "session" => session}, ack)
  end

  defp handshake(url, headers, message, ack) do
    with {:ok, upstream} <- RealtimeConnection.connect(url, headers) do
      update = Jason.encode!(message)
      deadline = System.monotonic_time(:millisecond) + @setup_timeout

      with {:ok, upstream} <- write_setup(upstream, {:text, update}),
           {:ok, conn, frames} <- await_ready(upstream, [], deadline, ack) do
        {:ok, {conn, frames}}
      else
        error ->
          RealtimeConnection.close(upstream)
          error
      end
    end
  end

  defp await_ready(conn, [], deadline, ack) do
    with {:ok, conn, frames} <- read_setup(conn, deadline) do
      await_ready(conn, frames, deadline, ack)
    end
  end

  defp await_ready(conn, [{:ping, bytes} | rest], deadline, ack) do
    with {:ok, conn} <- write_setup(conn, {:pong, bytes}) do
      await_ready(conn, rest, deadline, ack)
    end
  end

  defp await_ready(conn, [{:pong, _} | rest], deadline, ack),
    do: await_ready(conn, rest, deadline, ack)

  defp await_ready(conn, [{op, bytes} | rest], deadline, ack) when op in [:text, :binary] do
    case Jason.decode(bytes) do
      {:ok, %{"event_type" => "interaction.created", "interaction_id" => id}}
      when ack == {"interaction.created", nil} and is_binary(id) ->
        {:ok, conn, [{:text, {:duplex, id, "fresh"}} | rest]}

      {:ok, %{"event_type" => "interaction.connected"}}
      when is_tuple(ack) and elem(ack, 0) == "interaction.connected" ->
        {:ok, conn, [{:text, {:duplex, elem(ack, 1), "native_resumed"}} | rest]}

      {:ok, %{"event_type" => "interaction.created"}} when ack == "interaction.created" ->
        {:ok, conn, [{:text, :ready} | rest]}

      {:ok, %{"type" => ^ack}} ->
        {:ok, conn, [{:text, :ready} | rest]}

      {:ok, %{"type" => type}} when type in ["session.created", "rate_limits.updated"] ->
        await_ready(conn, rest, deadline, ack)

      other ->
        rejected(other)
    end
  end

  defp await_ready(_, frames, _, _), do: rejected(frames)

  def finalize(conn, live), do: elem(finalize_with_diagnostics(conn, live), 0)

  def finalize_with_diagnostics(_, %{closed: true} = live), do: {live, nil}

  def finalize_with_diagnostics(conn, live) do
    case RealtimeConnection.send_frame(conn, end_frame(live)) do
      {:ok, conn} -> drain_usage(conn, live, System.monotonic_time(:millisecond) + 1500)
      :error -> {live, VoiceDiagnostics.failure("shutdown", "write_failed")}
    end
  end

  def end_frame(%GPTLive{}), do: {:text, Jason.encode!(%{type: "session.close"})}

  def end_frame(%GeminiDuplex{}),
    do: {:text, Jason.encode!(%{event_type: "interaction.complete"})}

  # Older sockets may still expect the live struct directly.
  def await_usage(conn, live, deadline), do: elem(drain_usage(conn, live, deadline), 0)

  def drain_usage(conn, live, deadline), do: drain(conn, {live, nil}, deadline)

  defp drain(conn, {live, _} = receipt, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0 and not live.closed,
         {:ok, conn, frames} <- RealtimeConnection.recv(conn, remaining) do
      drain(conn, Enum.reduce(frames, receipt, &account/2), deadline)
    else
      _ -> receipt
    end
  end

  # Decoding a WebSocket read consumes every frame. Keep any receipt
  # following a fatal event without forwarding more content to the client.
  def trailing_usage(live, frames) when is_struct(live, GPTLive) or is_struct(live, GeminiDuplex),
    do: elem(Enum.reduce(frames, {live, nil}, &account/2), 0)

  def trailing_usage(live, _), do: live

  # Ignore late content. A failure can precede the final usage in the same read.
  defp account({opcode, bytes}, {live, failure} = receipt) when opcode in [:text, :binary] do
    with {:ok, msg} when is_map(msg) <- Jason.decode(bytes),
         true <- accounting?(live, msg) do
      case server(live, msg) do
        {:ok, next, [], []} -> {next, failure}
        :error -> {live, failure || VoiceDiagnostics.event("shutdown", msg)}
        _ -> receipt
      end
    else
      _ -> receipt
    end
  end

  defp account({:close, code, _}, {live, nil}) when code not in [nil, 1000],
    do: {live, VoiceDiagnostics.closed("shutdown", code)}

  defp account(_, receipt), do: receipt

  defp accounting?(%GPTLive{}, msg),
    do: msg["type"] in ["session.usage.updated", "session.closed", "response.event", "error"]

  defp accounting?(%GeminiDuplex{}, msg),
    do:
      msg["event_type"] in [
        "error",
        "interaction.status_update",
        "interaction.completed",
        "interaction.cancelled"
      ]
end
