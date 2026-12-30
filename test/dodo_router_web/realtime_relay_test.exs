defmodule DodoRouterWeb.RealtimeRelayTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.{GeminiDuplex, GPTLive}
  alias DodoRouterWeb.{LiveBridgeSocket, RealtimeRelay}

  test "five 20 ms audio frames survive an error in the same read, in order" do
    for {bridge, key, kind, payload} <- [
          {%GeminiDuplex{}, "event_type", "output.audio.append", "data"},
          {%GPTLive{}, "type", "session.output_audio.delta", "delta"}
        ] do
      state = %{target: %{bridge: bridge}}

      on_data = fn {_, bytes}, s ->
        with {:ok, next, messages} <- LiveBridgeSocket.server(s, bytes) do
          {:emit, Enum.map(messages, &{:text, Jason.encode!(&1)}), next}
        end
      end

      chunks = for n <- 1..5, do: :binary.copy(<<n * 100::little-signed-16>>, 480)

      frames =
        for pcm <- chunks,
            do: {:text, Jason.encode!(%{key => kind, payload => Base.encode64(pcm)})}

      error = {:text, Jason.encode!(%{key => "error"})}
      assert {:push, expected, _} = RealtimeRelay.relay(frames, state, on_data)

      assert {:stop, :normal, {1011, _}, ^expected, _} =
               RealtimeRelay.relay(frames ++ [error], state, on_data)

      assert Enum.map(expected, fn {:text, bytes} ->
               [part] = Jason.decode!(bytes)["serverContent"]["modelTurn"]["parts"]
               Base.decode64!(part["inlineData"]["data"])
             end) == chunks
    end
  end

  test "a failure and a final receipt in one read retain both, and discard late content" do
    state = %{target: %{bridge: %GPTLive{}}}

    events = [
      %{type: "error", error: %{code: "model_not_found"}},
      %{type: "session.output_transcript.delta", delta: "private"},
      %{type: "error", error: %{code: "server_error"}},
      %{type: "session.closed", usage: %{seconds: 7}}
    ]

    frames = Enum.map(events, &{:text, Jason.encode!(&1)})

    assert {:stop, :normal, {1011, _}, final} =
             RealtimeRelay.relay(frames, state, fn {_, bytes}, s ->
               LiveBridgeSocket.server(s, bytes)
             end)

    assert final.voice_failure["provider_code"] == "model_not_found"
    assert final.target.bridge.seconds == 7
    assert final.target.bridge.closed
    refute inspect(final) =~ "private"
  end

  test "relay preserves a mixed batch before callback stops and invalid frames" do
    frames = [{:text, "first"}, {:binary, "second"}]

    on_data = fn
      {:text, "stop"}, state -> {:stop, :normal, {1008, "refused"}, state}
      {:binary, _} = frame, state -> {:emit, [frame, {:text, "third"}], state}
      frame, state -> {:ok, frame, state}
    end

    expected = frames ++ [{:text, "third"}]

    assert {:stop, :normal, {1008, _}, ^expected, :state} =
             RealtimeRelay.relay(frames ++ [{:text, "stop"}], :state, on_data)

    assert {:stop, :normal, {1011, _}, ^expected, :state} =
             RealtimeRelay.relay(frames ++ [:invalid], :state, on_data)
  end
end
