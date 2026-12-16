defmodule DodoRouter.Proxy.GeminiReplayTest do
  use ExUnit.Case, async: false
  @behaviour WebSock
  alias DodoRouter.Proxy.GeminiReplay

  setup do
    parent = self()

    plug = fn conn, _ ->
      send(parent, {:key, Plug.Conn.get_req_header(conn, "x-goog-api-key")})
      WebSockAdapter.upgrade(conn, __MODULE__, parent, [])
    end

    server =
      start_supervised!({Bandit, plug: plug, port: 0, ip: {127, 0, 0, 1}, startup_log: false})

    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    old = Application.get_env(:dodo_router, :gemini_live_url)
    Application.put_env(:dodo_router, :gemini_live_url, "ws://127.0.0.1:#{port}/live")

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :gemini_live_url, old),
        else: Application.delete_env(:dodo_router, :gemini_live_url)
    end)
  end

  @model "gemini-3.1-flash-live-preview"
  @call %{"id" => "new", "name" => "lookup", "args" => %{"id" => 3}}
  @answer %{"id" => "new", "name" => "lookup", "response" => %{"result" => "ok"}}
  @history [%{"role" => "model", "parts" => [%{"text" => "earlier"}]}]

  test "continuous Google session starts empty and finishes with its own tool reply" do
    alias DodoRouter.Proxy.{SessionReplay, SessionProtocol}
    setup = SessionProtocol.setup("google", %{})

    clips = [
      %{pcm: <<1, 2>>, offset_ms: 0, log_id: "first"},
      %{pcm: <<3, 4>>, offset_ms: 80, log_id: "second"}
    ]

    assert {:ok, result} =
             SessionReplay.run("google", "example", @model, setup, clips, fn
               {:start, [@call]} -> {:ok, "round"}
               {:poll, "round"} -> [@answer]
               :clear -> :ok
             end)

    refute_received %{"clientContent" => _}
    assert_received %{"toolResponse" => %{"functionResponses" => [@answer]}}
    assert result.transcript["output"] == "answer"
    assert result.usage["totalTokenCount"] == 12

    assert Enum.map(
             Enum.filter(result.timeline, &(&1["type"] == "microphone")),
             & &1["offset_ms"]
           ) == [0, 80]
  end

  test "a simulated follow-up enters the same Google session and tools still run" do
    alias DodoRouter.Proxy.{SessionProtocol, SessionReplay, VoiceListener}

    clips =
      for {id, sample} <- [{"one", 1}, {"repeat", 2}],
          do: %{log_id: id, recorded_offset_ms: 0, pcm: :binary.copy(<<sample, 0>>, 1600)}

    {:ok, policy} =
      VoiceListener.validate(
        %{
          "mode" => "counterfactual",
          "listener" => %{"steps" => [%{"if_waiting" => "repeat", "patience_ms" => 200}]}
        },
        clips
      )

    tools = fn
      {:start, [@call]} -> {:ok, "round"}
      {:poll, "round"} -> [@answer]
      :clear -> :ok
    end

    assert {:ok, result} =
             SessionReplay.run(
               "google",
               "example",
               @model,
               SessionProtocol.setup("google", %{}),
               clips,
               tools,
               policy
             )

    assert_received %{"setup" => _}
    refute_received %{"setup" => _}
    assert_received %{"toolResponse" => %{"functionResponses" => [@answer]}}

    assert Enum.any?(
             result.timeline,
             &match?(
               %{
                 "type" => "microphone",
                 "log_id" => "repeat",
                 "offset_ms" => 300,
                 "evidence" => "simulated"
               },
               &1
             )
           )
  end

  test "initial history, explicit activity, tool roundtrip and terminal measurements" do
    setup = %{
      "generationConfig" => %{"thinkingConfig" => %{"thinkingLevel" => "LOW"}},
      "realtimeInputConfig" => %{"automaticActivityDetection" => %{"disabled" => true}}
    }

    assert {:ok, result} =
             GeminiReplay.run("example", @model, setup, @history, <<1, 2>>, fn [@call] ->
               {:ok, [@answer]}
             end)

    assert_received {:key, ["example"]}
    assert_received %{"setup" => sent}
    assert sent["generationConfig"] == setup["generationConfig"]
    assert sent["model"] == "models/" <> @model
    assert sent["historyConfig"]["initialHistoryInClientContent"]
    assert_received %{"clientContent" => %{"turns" => @history, "turnComplete" => true}}
    assert_received %{"realtimeInput" => %{"activityStart" => %{}}}

    assert_received %{
      "realtimeInput" => %{"audio" => %{"data" => "AQI=", "mimeType" => "audio/pcm;rate=16000"}}
    }

    assert_received %{"realtimeInput" => %{"activityEnd" => %{}}}
    assert_received %{"toolResponse" => %{"functionResponses" => [@answer]}}
    assert result.usage["totalTokenCount"] == 12
    assert result.transcript == %{"input" => "question", "output" => "answer"}
    assert result.status == "completed"

    assert {%{"output" => "saved"}, [%{wav: <<"RIFF", _::binary-size(40), 1, 2>>}]} =
             result.capture

    assert result.ttfb_ms >= 0 and result.latency_ms >= result.ttfb_ms

    assert Enum.map(result.timeline, & &1["type"]) ==
             ~w(tool_call tool_response input_transcript first_reply_audio output_transcript turn_completed)
  end

  test "automatic detection flushes audio and handles tool calls after IN_PROGRESS" do
    assert {:error, "not recorded"} =
             GeminiReplay.run("example", @model, %{}, [], <<1, 2>>, fn [@call] ->
               {:error, "not recorded"}
             end)

    assert_received %{"setup" => setup}
    refute Map.has_key?(setup, "historyConfig")
    refute_received %{"clientContent" => _}
    assert_received %{"realtimeInput" => %{"audioStreamEnd" => true}}
    refute_received %{"toolResponse" => _}
  end

  test "Gemini 4 waits for idle after background tool use" do
    assert {:ok, result} =
             GeminiReplay.run("example", "gemini-4-live", %{}, [], <<1, 2>>, fn [@call] ->
               {:ok, [@answer]}
             end)

    assert result.transcript["output"] == "answer"
    assert result.usage["totalTokenCount"] == 12
  end

  test "3.8 emits a separate completion for the function call before audio" do
    setup = %{"realtimeInputConfig" => %{"automaticActivityDetection" => %{"disabled" => true}}}

    assert {:ok, result} =
             GeminiReplay.run("example", "gemini-3.8-live", setup, [], <<1, 2>>, fn [@call] ->
               {:ok, [@answer]}
             end)

    assert result.transcript["output"] == "answer"
    assert result.usage["totalTokenCount"] == 26
  end

  @impl true
  def init(parent), do: {:ok, parent}
  @impl true
  def handle_in({raw, _}, parent) do
    msg = Jason.decode!(raw)
    send(parent, msg)

    case msg do
      %{"setup" => %{"model" => "models/gemini-3.8-live"}} ->
        Process.put(:split_turn, true)
        reply(parent, %{setupComplete: %{}})

      %{"setup" => _} ->
        reply(parent, %{setupComplete: %{}})

      %{"realtimeInput" => %{"audioStreamEnd" => true}} ->
        Process.put(:reasoning, true)

        {:push,
         [
           {:binary,
            Jason.encode!(%{
              serverContent: %{turnComplete: true, interactionStatus: "IN_PROGRESS"}
            })},
           {:binary, Jason.encode!(%{toolCall: %{functionCalls: [@call]}})}
         ], parent}

      %{"realtimeInput" => %{"activityEnd" => _}} ->
        reply(parent, %{toolCall: %{functionCalls: [@call]}})

      %{"toolResponse" => _} ->
        if Process.get(:split_turn) do
          send(self(), :answer)

          reply(parent, %{
            serverContent: %{turnComplete: true},
            usageMetadata: %{totalTokenCount: 14}
          })
        else
          answer(parent)
        end

      _ ->
        {:ok, parent}
    end
  end

  defp answer(parent) do
    reply(parent, %{
      usageMetadata: %{totalTokenCount: 12},
      serverContent: %{
        inputTranscription: %{text: "question"},
        outputTranscription: %{text: "answer"},
        modelTurn: %{
          parts: [%{inlineData: %{data: "AQI=", mimeType: "audio/pcm;rate=24000"}}]
        },
        interactionStatus: if(Process.get(:reasoning), do: "IDLE"),
        turnComplete: !Process.get(:reasoning)
      }
    })
  end

  defp reply(parent, data), do: {:push, {:binary, Jason.encode!(data)}, parent}
  @impl true
  def handle_info(:answer, parent), do: answer(parent)
  def handle_info(_, parent), do: {:ok, parent}
end
