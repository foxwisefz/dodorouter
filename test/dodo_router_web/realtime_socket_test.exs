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
              reporter =
                if context[:capture],
                  do: fn event, payload -> send(parent, {event, payload}) end,
                  else: on_response_done

              {:ok, upstream, reporter}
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

  @tag :capture
  test "attributes early and late input by item ID, even across overlapping responses", %{
    base: base
  } do
    {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:provider_socket, provider}, 2_000
    item = fn id -> %{id: id, type: "message", role: "assistant", content: []} end

    link = fn id, user ->
      %{type: "conversation.item.added", item: item.(id), previous_item_id: user}
    end

    input = fn user, text ->
      %{
        type: "conversation.item.input_audio_transcription.completed",
        item_id: user,
        content_index: 0,
        transcript: text
      }
    end

    done = fn id, output -> %{type: "response.done", response: %{id: id, output: output}} end

    events = [
      link.("answer1", "user1"),
      link.("answer2", "user2"),
      input.("user2", "Second question"),
      %{
        type: "response.output_audio_transcript.delta",
        response_id: "r1",
        item_id: "answer1",
        output_index: 0,
        content_index: 0,
        delta: "Partial"
      },
      %{
        type: "response.output_audio_transcript.done",
        response_id: "r1",
        item_id: "answer1",
        output_index: 0,
        content_index: 0,
        transcript: "First answer"
      },
      done.("r1", [item.("answer1")]),
      done.("r2", [
        %{
          item.("answer2")
          | content: [%{type: "output_audio", transcript: "Second answer", audio: "AUDIO_SECRET"}]
        }
      ]),
      done.("outside", [item.("unlinked")]),
      input.("user1", "First question")
    ]

    frames = Enum.map(events, &{:text, Jason.encode!(&1)})
    send(provider, {:finish_with, frames})
    {received, _} = read_through_close(client)
    assert received == [{:text, @created} | frames] ++ [{:close, 1000, "session ended"}]

    assert_receive {:response_done,
                    %{log_id: first, capture: {%{"output" => "First answer"}, []}}}

    assert_receive {:response_done,
                    %{capture: {%{"input" => "Second question", "output" => "Second answer"}, []}}}

    assert_receive {:response_done, %{capture: {empty, []}}}
    assert empty == %{}
    assert_receive {:input_transcript, %{log_id: ^first, text: "First question", flags: []}}
  end

  test "reports an upgrade denial without leaking the upstream response", %{base: base} do
    assert {:error, {:http, 429}} = RealtimeConnection.connect(base <> "/unavailable", [])
    assert {:ok, client} = RealtimeConnection.connect(base <> "/denied", [])
    {[{:text, error}, {:close, 1011, _}], _} = read_through_close(client)

    assert %{"type" => "error", "event_id" => "event_" <> _, "error" => %{"message" => _}} =
             Jason.decode!(error)

    refute error =~ "test denial"
  end

  @tag :capture
  test "an explicitly empty final transcript clears partial words and duplicate terminal events log once",
       %{base: base} do
    {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:provider_socket, provider}, 2_000

    delta = %{
      type: "response.audio_transcript.delta",
      response_id: "r",
      output_index: 0,
      content_index: 0,
      delta: "Partial"
    }

    item = %{
      type: "message",
      id: "answer",
      role: "assistant",
      content: [%{type: "audio", transcript: ""}]
    }

    done = %{type: "response.done", response: %{id: "r", status: "cancelled", output: [item]}}
    frames = Enum.map([delta, done, done], &{:text, Jason.encode!(&1)})
    send(provider, {:finish_with, frames})
    {received, _} = read_through_close(client)
    assert received == [{:text, @created} | frames] ++ [{:close, 1000, "session ended"}]
    assert_receive {:response_done, %{capture: {transcript, []}}}
    assert transcript == %{}
    refute_received {:response_done, _}
  end

  @tag :log_exit
  test "keeps serving the session if the usage reporter exits", %{base: base} do
    {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:provider_socket, provider}, 2_000
    send(provider, :finish)
    {frames, _} = read_through_close(client)
    assert frames == [{:text, @created}, {:text, @finished}, {:close, 1000, "session ended"}]
  end

  @tag :capture
  test "a late transcript for an evicted response cannot attach to a newer log", %{base: base} do
    {:ok, client} = RealtimeConnection.connect(base <> "/relay", [])
    assert_receive {:provider_socket, provider}, 2_000

    events =
      for n <- 1..70,
          event <- [
            %{
              type: "conversation.item.created",
              previous_item_id: "user_#{n}",
              item: %{id: "answer_#{n}", role: "assistant"}
            },
            %{
              type: "response.done",
              response: %{id: "response_#{n}", output: [%{id: "answer_#{n}"}]}
            }
          ],
          do: event

    late = %{
      type: "conversation.item.input_audio_transcription.completed",
      item_id: "user_1",
      content_index: 0,
      transcript: "First"
    }

    frames = Enum.map(events ++ [late], &{:text, Jason.encode!(&1)})
    send(provider, {:finish_with, frames})
    {received, _} = read_through_close(client)
    assert received == [{:text, @created} | frames] ++ [{:close, 1000, "session ended"}]
    refute_received {:input_transcript, _}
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

  def handle_info({:finish_with, frames}, parent),
    do: {:stop, :normal, {1000, "session ended"}, frames, parent}

  @impl WebSock
  def terminate(_reason, parent), do: send(parent, :upstream_closed)
end
