defmodule DodoRouter.Proxy.GPTLiveTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.{GPTLive, LiveSetup}

  defp call(name, id) do
    %{
      "type" => "response.event",
      "event" => %{
        "type" => "response.output_item.done",
        "item" => %{
          "type" => "function_call",
          "name" => name,
          "call_id" => id,
          "arguments" => "{}"
        }
      }
    }
  end

  defp result(id),
    do: %{
      "toolResponse" => %{"functionResponses" => [%{"id" => id, "response" => %{"ok" => true}}]}
    }

  test "unconfirmed zero duration and missing tool usage cannot imply a free call" do
    {:ok, session} =
      LiveSetup.convert(%{"tools" => [%{"functionDeclarations" => [%{"name" => "lookup"}]}]})

    s = GPTLive.new(session, "writer")
    {_, gap} = GPTLive.boundary(s, "output_gap")
    assert DodoRouter.Models.AudioCost.estimate(nil, :gpt_live, gap["_openai_usage"]) == nil
    {:ok, s, [], _} = GPTLive.server(s, call("lookup", "c1"))

    {:ok, s, [], []} =
      GPTLive.server(s, %{"type" => "session.closed", "usage" => %{"seconds" => 10}})

    {_, close} = GPTLive.boundary(s, "socket_close")
    assert DodoRouter.Models.AudioCost.estimate(nil, :gpt_live, close["_openai_usage"]) == nil
  end

  test "session.closed without a final duration keeps earlier seconds provisional" do
    {:ok, session} = LiveSetup.convert(%{})
    s = GPTLive.new(session, nil)

    assert {:ok, s, [], []} =
             GPTLive.server(s, %{"type" => "session.usage.updated", "usage" => %{"seconds" => 4}})

    assert {:ok, s, [], []} = GPTLive.server(s, %{"type" => "session.closed"})
    assert s.end_result == %{"outcome" => "completed", "usage" => "provisional"}
    {_, frame} = GPTLive.boundary(s, "socket_close")
    assert %{"seconds" => 4, "finalized" => false} = frame["_openai_usage"]
  end

  test "continuous silence is forwarded but does not start or postpone a turn" do
    {:ok, session} = LiveSetup.convert(%{})
    s = GPTLive.new(session, nil)
    silence = %{"type" => "session.output_audio.delta", "delta" => "AAAAAA=="}
    assert {:ok, ^s, [], [_]} = GPTLive.server(s, silence)
    assert {:ok, active, [], [_]} = GPTLive.server(s, %{silence | "delta" => "AAE="})
    assert {:ok, ^active, [], [_]} = GPTLive.server(active, silence)
    ref = active.timer
    assert_receive {:timeout, ^ref, :gpt_live_gap}, 1600
    {done, _} = GPTLive.boundary(active, "output_gap")
    assert {:ok, ^done, [], [_]} = GPTLive.server(done, silence)
  end

  test "only declared functions run, once, with correctly matched parallel results" do
    {:ok, session} =
      LiveSetup.convert(%{"tools" => [%{"functionDeclarations" => [%{"name" => "search"}]}]})

    s = GPTLive.new(session, "writer")
    assert :error = GPTLive.server(s, call("delete", "d"))
    assert {:ok, s, [], [_]} = GPTLive.server(s, call("search", "a"))
    assert :error = GPTLive.server(s, call("search", "a"))
    assert {:ok, s, [], [_]} = GPTLive.server(s, call("search", "b"))
    assert :error = GPTLive.client(s, result("other"))
    assert {:ok, s, [%{"item" => %{"call_id" => "b"}}], []} = GPTLive.client(s, result("b"))
    assert :error = GPTLive.client(s, result("b"))

    assert {:ok, s, [%{"item" => %{"call_id" => "a"}}, %{"type" => "response.create"}], []} =
             GPTLive.client(s, result("a"))

    assert :error = GPTLive.server(s, call("search", "a"))
  end

  test "speech overlap doesn't cancel tools or claim an interruption" do
    {:ok, session} = LiveSetup.convert(%{})
    s = GPTLive.new(session, nil)

    assert {:ok, s, [], [_]} =
             GPTLive.server(s, %{"type" => "session.output_audio.delta", "delta" => "AAE="})

    assert {:ok, s, [], []} = GPTLive.client(s, %{"realtimeInput" => %{"activityStart" => %{}}})

    assert {:ok, s, [], [input]} =
             GPTLive.server(s, %{"type" => "session.input_transcript.delta", "delta" => "mhm"})

    refute input["serverContent"]["interrupted"]
    assert s.timer
  end
end
