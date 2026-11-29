defmodule DodoRouterWeb.GeminiLiveSocketTest do
  use ExUnit.Case, async: true
  @behaviour WebSock

  alias DodoRouter.Proxy.RealtimeConnection
  alias DodoRouterWeb.GeminiLiveSocket

  @target %{provider_key_id: "key-one", model: "gemini-3.1-flash-live-preview"}
  @ack ~s({"setupComplete":{}})
  @audio ~s({"realtimeInput":{"audio":{"mimeType":"audio/pcm;rate=16000","data":"AQI="}}})
  @out ~s({"serverContent":{"modelTurn":{"parts":[{"inlineData":{"mimeType":"audio/pcm;rate=24000","data":"AwQ="}}]}}})

  setup do
    parent = self()

    plug = fn conn, _ ->
      case conn.path_info do
        ["provider"] ->
          WebSockAdapter.upgrade(conn, __MODULE__, parent, [])

        [router] ->
          base = "ws://127.0.0.1:#{conn.port}/provider"

          connect = fn setup, opcode, target ->
            send(parent, {:connect, target})

            with {:ok, upstream} <- RealtimeConnection.connect(base, []),
                 {:ok, upstream, frames} <-
                   GeminiLiveSocket.setup(upstream, @target.model, setup, opcode) do
              on_turn = fn usage, status -> send(parent, {:turn, usage, status}) end
              {:ok, upstream, frames, on_turn, @target}
            end
          end

          WebSockAdapter.upgrade(
            conn,
            GeminiLiveSocket,
            %{connect: connect, router_id: router},
            []
          )
      end
    end

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{base: "ws://127.0.0.1:#{port}"}
  end

  test "pins the first setup, relays both opcodes, and counts an interrupted turn once", %{
    base: base
  } do
    {:ok, client} = RealtimeConnection.connect(base <> "/one", [])

    setup = %{
      "model" => "models/foreign",
      "generationConfig" => %{"responseModalities" => ["AUDIO"]}
    }

    {:ok, client} =
      RealtimeConnection.send_frame(client, {:binary, Jason.encode!(%{setup: setup})})

    assert_receive {:setup, :binary, configured, provider}, 2000
    assert configured == Map.put(setup, "model", "models/" <> @target.model)
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, @audio})
    assert_receive {:forwarded, {:text, @audio}}, 2000

    send(
      provider,
      {:messages,
       [
         {:binary, @out},
         {:text, ~s({"usageMetadata":{"promptTokenCount":3}})},
         {:binary,
          ~s({"usageMetadata":{"promptTokenCount":5},"serverContent":{"interrupted":true}})},
         {:text, ~s({"server_content":{"turn_complete":true}})},
         {:binary,
          ~s({"usage_metadata":{"response_token_count":7,"response_tokens_details":[{"modality":"AUDIO","token_count":7}]},"server_content":{"turn_complete":true}})}
       ]}
    )

    assert_receive {:turn, %{"promptTokenCount" => 5}, "interrupted"}, 2000

    assert_receive {:turn,
                    %{
                      "responseTokenCount" => 7,
                      "responseTokensDetails" => [%{"modality" => "AUDIO", "tokenCount" => 7}]
                    }, "completed"},
                   2000

    {frames, _} = read_frames(client, 6)
    assert [{:binary, @ack}, {:binary, @out} | _] = frames
  end

  test "wraps and unwraps a handle only for its originating router and target", %{base: base} do
    {client, provider} = open(base <> "/one", %{"sessionResumption" => %{}})
    update = ~s({"sessionResumptionUpdate":{"resumable":true,"newHandle":"provider-secret"}})
    send(provider, {:messages, [{:binary, update}]})
    {[{:binary, data}], _} = read_frames(client, 1)
    %{"sessionResumptionUpdate" => %{"newHandle" => wrapped}} = Jason.decode!(data)
    refute data =~ "provider-secret"
    resume = %{"session_resumption" => %{"handle" => wrapped}}
    {_client, _provider} = open(base <> "/one", resume, @target)
    assert_receive {:configured_resume, "provider-secret"}

    for {router, handle} <- [{"two", wrapped}, {"one", "provider-secret"}] do
      {:ok, client} = RealtimeConnection.connect(base <> "/" <> router, [])

      {:ok, client} =
        RealtimeConnection.send_frame(
          client,
          {:text, Jason.encode!(%{setup: %{sessionResumption: %{handle: handle}}})}
        )

      {frames, _} = read_frames(client, 1)
      assert {:close, 1008, _} = List.last(frames)
      refute_receive {:connect, _}, 20
    end
  end

  test "refuses additional setup and refuses audio before initial setup", %{base: base} do
    {client, _provider} = open(base <> "/one", %{})

    {:ok, client} =
      RealtimeConnection.send_frame(client, {:text, ~s({"setup":{"model":"other"}})})

    {frames, _} = read_frames(client, 1)
    assert {:close, 1008, _} = List.last(frames)
    {:ok, client} = RealtimeConnection.connect(base <> "/one", [])
    {:ok, client} = RealtimeConnection.send_frame(client, {:binary, @audio})
    {frames, _} = read_frames(client, 1)
    assert {:close, 1008, _} = List.last(frames)
    refute_receive {:connect, _}, 20
  end

  test "serializes a single pinned identity even with duplicate setup and model keys", %{
    base: base
  } do
    {:ok, client} = RealtimeConnection.connect(base <> "/one", [])
    raw = ~s({"setup":{"model":"first","model":"second"},"setup":{"model":"third"}})
    {:ok, _client} = RealtimeConnection.send_frame(client, {:text, raw})
    assert_receive {:setup, :text, %{"model" => model}, _}, 2000
    assert model == "models/" <> @target.model
  end

  test "consumes a rejected handshake before any already buffered client events can redial" do
    parent = self()

    {:ok, initial} =
      GeminiLiveSocket.init(%{
        router_id: "one",
        connect: fn _, _, _ ->
          send(parent, :redialed)
          {:error, :upstream_unavailable}
        end
      })

    {:stop, _, _, closed} = GeminiLiveSocket.handle_in({@audio, opcode: :text}, initial)
    assert {:ok, _} = GeminiLiveSocket.handle_in({~s({"setup":{}}), opcode: :text}, closed)
    refute_received :redialed
  end

  defp open(url, setup, target \\ nil) do
    {:ok, client} = RealtimeConnection.connect(url, [])
    {:ok, client} = RealtimeConnection.send_frame(client, {:text, Jason.encode!(%{setup: setup})})
    assert_receive {:connect, ^target}, 2000
    assert_receive {:setup, :text, _, provider}, 2000
    {[{:binary, @ack}], client} = read_frames(client, 1)
    {client, provider}
  end

  defp read_frames(client, count, previous \\ []) do
    receive do
      message when elem(message, 0) in [:tcp, :ssl, :realtime_initial_data] ->
        {:ok, client, frames} = RealtimeConnection.stream(client, message)
        next = previous ++ frames
        if length(next) >= count, do: {next, client}, else: read_frames(client, count, next)
    after
      2000 -> flunk("Timed out with #{length(previous)} frames")
    end
  end

  @impl true
  def init(parent), do: {:ok, parent}

  @impl true
  def handle_in({data, opcode: opcode}, parent) do
    case Jason.decode!(data) do
      %{"setup" => setup} ->
        send(parent, {:setup, opcode, setup, self()})

        if handle = get_in(setup, ["session_resumption", "handle"]),
          do: send(parent, {:configured_resume, handle})

        {:push, {:binary, @ack}, parent}

      _ ->
        send(parent, {:forwarded, {opcode, data}})
        {:ok, parent}
    end
  end

  @impl true
  def handle_info({:messages, frames}, parent), do: {:push, frames, parent}
end
