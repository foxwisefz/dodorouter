defmodule DodoRouterWeb.RealtimeSocketTest do
  use ExUnit.Case, async: true
  @behaviour WebSock

  alias DodoRouter.Proxy.RealtimeConnection
  alias DodoRouterWeb.RealtimeSocket

  @input ~s({"type":"input_audio_buffer.append","audio":"AAECAwQ="})
  @output ~s({"type":"response.output_audio.delta","delta":"BQYHCA=="})
  @finished ~s({"type":"response.done","response":{"id":"resp_1","usage":{"input_tokens":4}}})

  @created ~s({"type":"session.created","session":{"id":"sess_1"}})

  setup context do
    parent = self()

    on_response_done = fn response ->
      if context[:log_exit], do: exit(:log_unavailable)
      send(parent, {:response_done, response})
    end

    plug = fn conn, _ ->
      case conn.request_path do
        "/provider" ->
          send(
            parent,
            {:handshake, conn.query_string, Plug.Conn.get_req_header(conn, "authorization")}
          )

          WebSockAdapter.upgrade(conn, __MODULE__, parent, [])

        "/unavailable" ->
          Plug.Conn.send_resp(conn, 429, "test denial")

        path ->
          connect = fn ->
            provider = if path == "/denied", do: "unavailable", else: "provider"
            url = "ws://127.0.0.1:#{conn.port}/#{provider}?model=gpt-realtime-2.1"

            with {:ok, upstream} <-
                   RealtimeConnection.connect(url, [{"authorization", "Bearer test-key"}]) do
              {:ok, upstream, on_response_done}
            end
          end

          WebSockAdapter.upgrade(conn, RealtimeSocket, %{connect: connect}, [])
      end
    end

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{base: "ws://127.0.0.1:#{port}"}
  end

  test "preserves audio events in both directions and the provider's close", %{base: base} do
    assert {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:handshake, "model=gpt-realtime-2.1", ["Bearer test-key"]}, 2_000
    assert_receive {:provider_socket, provider}, 2_000
    assert {:ok, client} = RealtimeConnection.send_frame(client, {:text, @input})
    assert_receive {:client_frame, @input}, 2_000
    send(provider, :finish)
    {frames, _client} = read_through_close(client)

    assert frames == [
             {:text, @created},
             {:text, @output},
             {:text, @finished},
             {:close, 1000, "session ended"}
           ]

    assert_receive {:response_done, %{"id" => "resp_1", "usage" => %{"input_tokens" => 4}}}
  end

  test "releases the upstream when the client hangs up", %{base: base} do
    assert {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:provider_socket, _}, 2_000
    RealtimeConnection.close(client)
    assert_receive :upstream_closed, 1_000
  end

  test "reports an upgrade denial without leaking the upstream response", %{base: base} do
    assert {:error, {:http, 429}} = RealtimeConnection.connect(base <> "/unavailable", [])
    assert {:ok, client} = RealtimeConnection.connect(base <> "/denied", [])
    {[{:text, error}, {:close, 1011, _}], _} = read_through_close(client)

    assert %{"type" => "error", "event_id" => "event_" <> _, "error" => %{"message" => _}} =
             Jason.decode!(error)

    refute error =~ "test denial"
  end

  @tag :log_exit
  test "keeps serving the session if the usage reporter exits", %{base: base} do
    {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:provider_socket, provider}, 2_000
    send(provider, :finish)
    {frames, _} = read_through_close(client)
    assert frames == [{:text, @created}, {:text, @finished}, {:close, 1000, "session ended"}]
  end

  defp read_through_close(client, accumulated \\ []) do
    receive do
      message when elem(message, 0) in [:tcp, :ssl, :realtime_initial_data] ->
        {:ok, client, frames} = RealtimeConnection.stream(client, message)
        all = accumulated ++ frames

        if Enum.any?(frames, &(elem(&1, 0) == :close)),
          do: {all, client},
          else: read_through_close(client, all)
    after
      2_000 -> flunk("timed out waiting for a close frame, received #{inspect(accumulated)}")
    end
  end

  @impl WebSock
  def init(parent) do
    send(parent, {:provider_socket, self()})
    {:push, {:text, @created}, parent}
  end

  @impl WebSock
  def handle_in({data, opcode: :text}, parent) do
    send(parent, {:client_frame, data})
    {:push, {:text, @output}, parent}
  end

  @impl WebSock
  def handle_info(:finish, parent),
    do: {:stop, :normal, {1000, "session ended"}, {:text, @finished}, parent}

  @impl WebSock
  def terminate(_reason, parent), do: send(parent, :upstream_closed)
end
