defmodule DodoRouter.Proxy.GeminiDuplexTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.GeminiDuplex, as: Duplex

  test "Duplex startup noise is forwarded without starting or extending a turn" do
    s = Duplex.new(%{"tools" => []})

    frame = fn peak ->
      %{
        "event_type" => "output.audio.append",
        "data" => Base.encode64(<<peak::little-signed-16, -peak::little-signed-16>>)
      }
    end

    # Live startup burst peaked at 86 with mean absolute amplitude 11.
    noise = %{
      "event_type" => "output.audio.append",
      "data" => Base.encode64(:binary.copy(<<86::little-signed-16, 0::112>>, 120))
    }

    assert {:ok, ^s, [], [msg]} = Duplex.server(s, noise)
    assert hd(msg["serverContent"]["modelTurn"]["parts"])["inlineData"]["data"] == noise["data"]
    assert {:ok, active, [], [_]} = Duplex.server(s, frame.(128))
    assert is_reference(active.timer)
    assert {:ok, ^active, [], [_]} = Duplex.server(active, noise)
  end

  test "only declared calls can receive a result, exactly once" do
    state = Duplex.new(%{"tools" => [%{"name" => "find"}]})
    call = %{"event_type" => "function_call", "name" => "find", "call_id" => "1"}
    assert :error = Duplex.server(state, %{call | "name" => "write"})
    assert {:ok, next, [], [_]} = Duplex.server(state, call)
    assert :error = Duplex.server(next, call)

    reply = fn name ->
      %{
        "toolResponse" => %{
          "functionResponses" => [%{"id" => "1", "name" => name, "response" => %{"value" => 2}}]
        }
      }
    end

    assert :error = Duplex.client(next, reply.("write"))
    assert {:ok, done, [%{"result" => %{"value" => 2}}], []} = Duplex.client(next, reply.("find"))
    assert :error = Duplex.client(done, reply.("find"))
  end

  test "reject forced tool selection before opening a billable connection" do
    assert {:error, :unsupported_setup} =
             DodoRouter.Proxy.VoiceEngine.connect_duplex("invalid", [], %{
               "tool_choice" => "required",
               "tools" => []
             })
  end

  test "silence and provisional captions do not manufacture response boundaries" do
    s = Duplex.new(%{"tools" => []})

    assert {:ok, ^s, [], []} =
             Duplex.server(s, %{
               "event_type" => "output.transcript.delta",
               "source" => "model",
               "text" => "draft",
               "transcription_type" => "interim"
             })

    assert {:ok, ^s, [], [_]} =
             Duplex.server(s, %{"event_type" => "output.audio.append", "data" => "AAAAAA=="})

    assert :error =
             Duplex.client(s, %{
               "realtimeInput" => %{
                 "audio" => %{"mimeType" => "audio/pcm;rate=24000", "data" => "AAAAAA=="}
               }
             })

    assert {:ok, s, [], []} =
             Duplex.server(s, %{
               "event_type" => "interaction.status_update",
               "usage" => %{"seconds" => 3}
             })

    assert {_, %{"usageMetadata" => %{"cumulativeUsage" => %{"seconds" => 3}}}} =
             Duplex.boundary(s, "output_gap")
  end
end
