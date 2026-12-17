ExUnit.start()
Code.require_file("dodo_voice_replay.ex", __DIR__)

defmodule DodoVoiceReplayTest do
  use ExUnit.Case, async: true

  @args %{
    "session_id" => "session",
    "log_id" => "turn",
    "provider_key_id" => "key",
    "model" => "gemini-live",
    "thinking_level" => "low",
    "system_prompt" => "Be brief",
    "setup" => %{"generationConfig" => %{"temperature" => 0.5}}
  }
  @call %{"name" => "tell_story", "args" => %{"topic" => "owl"}, "id" => "first"}
  @waiting %{"status" => "waiting_for_tools", "round_id" => "one", "calls" => [@call]}
  @done %{
    "status" => "completed",
    "log_id" => "candidate",
    "transcript" => %{"output" => "Hello"}
  }

  test "compare matching listener tracks and keep unknown playback and cost unknown" do
    mic = %{"type" => "microphone", "log_id" => "input", "offset_ms" => 0, "duration_ms" => 300}

    a =
      Map.merge(@done, %{
        "timeline" => [
          mic,
          %{"type" => "tool_call", "name" => "search"},
          %{"type" => "interrupted"},
          %{"type" => "tool_cancelled", "ids" => ["first"]}
        ],
        "list_cost_usd" => 0.05
      })

    b =
      Map.merge(@done, %{
        "timeline" => [mic, %{"type" => "first_reply_audio", "offset_ms" => 400}]
      })

    assert {:ok, %{left: left, right: right}} = DodoVoiceReplay.compare_sessions(a, b)
    assert left.tools == %{"search" => 1}
    assert left.interruptions == 1 and left.cancelled_calls == 1
    assert left.list_cost_usd == 0.05 and right.list_cost_usd == nil
    assert right.first_generated_audio_ms == 400
    assert left.first_generated_audio_ms == nil and right.first_playback_ms == nil

    assert {:error, :different_inputs} =
             DodoVoiceReplay.compare_sessions(a, %{
               b
               | "timeline" => [%{mic | "log_id" => "other"}]
             })
  end

  test "compare divergent reactions only for the same opening and listener rules" do
    mic = %{"type" => "microphone", "log_id" => "opening"}
    policy = %{"steps" => [%{"patience_ms" => 3000, "if_waiting" => "retry"}]}

    a =
      Map.merge(@done, %{
        "mode" => "counterfactual",
        "listener" => policy,
        "timeline" => [mic, %{"type" => "listener_decision", "branch" => "if_answered"}]
      })

    b = %{
      a
      | "timeline" => [
          mic,
          %{"type" => "listener_decision", "branch" => "if_waiting", "log_id" => "retry"},
          %{mic | "log_id" => "retry"}
        ]
    }

    assert {:ok, %{left: left, right: right}} = DodoVoiceReplay.compare_sessions(a, b)
    assert left.simulated_followups == 0 and right.simulated_followups == 1
    assert right.first_playback_ms == nil

    assert {:error, :different_inputs} =
             DodoVoiceReplay.compare_sessions(a, %{a | "listener" => %{}})

    assert {:error, :different_inputs} =
             DodoVoiceReplay.compare_sessions(a, %{a | "mode" => "historical"})
  end

  defp bridge(replies, submit_reply \\ {:ok, %{}}) do
    owner = self()
    {:ok, state} = Agent.start_link(fn -> replies end)

    fn
      "replay_voice_session", args ->
        send(owner, {:session_start, args})
        {:ok, %{"replay_id" => "run"}}

      "replay_voice_turn", args ->
        send(owner, {:start, args})
        {:ok, %{"replay_id" => "run"}}

      "get_voice_replay", %{"replay_id" => "run"} ->
        Agent.get_and_update(state, fn [next | rest] -> {{:ok, next}, rest} end)

      "submit_voice_tool_results", args ->
        send(owner, {:submit, args})
        submit_reply
    end
  end

  test "one paid start, ordered batches, duplicate poll and a second tool round" do
    owner = self()
    batch = %{@waiting | "calls" => [@call, %{@call | "id" => "second"}]}

    mcp =
      bridge([
        %{"status" => "running"},
        batch,
        batch,
        %{@waiting | "round_id" => "two", "calls" => [%{@call | "id" => "third"}]},
        @done
      ])

    handler = fn call ->
      send(owner, {:called, call["id"]})
      {:ok, %{"text" => call["args"]["topic"]}}
    end

    assert {:ok, @done} = DodoVoiceReplay.run(@args, mcp, handler, poll_ms: 1)
    assert_received {:start, args}
    assert args == Map.put(@args, "tool_mode", "live")

    assert_received {:submit,
                     %{
                       "replay_id" => "run",
                       "round_id" => "one",
                       "results" => [
                         %{"id" => "first", "response" => %{"text" => "owl"}},
                         %{"id" => "second", "response" => %{"text" => "owl"}}
                       ]
                     }}

    assert_received {:submit, %{"round_id" => "two", "results" => [%{"id" => "third"}]}}
    for id <- ~w(first second third), do: assert_received({:called, ^id})
    refute_received {:called, _}
    refute_received {:start, _}
    refute_received {:submit, _}
  end

  test "ambiguous submission is returned with replay ID and no retries" do
    mcp = bridge([@waiting], {:error, :network})
    assert {:error, {"run", :network}} = DodoVoiceReplay.run(@args, mcp, fn _ -> {:ok, %{}} end)
    assert_received {:submit, _}
    refute_received {:submit, _}
  end

  test "duplicate IDs are rejected before executing any tools" do
    mcp = bridge([%{@waiting | "calls" => [@call, @call]}])
    owner = self()

    assert {:error, {"run", :invalid_round}} =
             DodoVoiceReplay.run(@args, mcp, fn _ -> send(owner, :called) end)

    refute_received :called
    refute_received {:submit, _}
  end

  test "a stalled backend times out before submission" do
    assert {:error, {"run", :timeout}} =
             DodoVoiceReplay.run(@args, bridge([@waiting]), fn _ -> Process.sleep(:infinity) end,
               round_ms: 50
             )

    refute_received {:submit, _}
  end

  test "publish a playback window once and route app reports to its replay and step" do
    window = %{"step" => 1, "deadline_ms" => 2300, "offset_ms" => 450}
    running = %{"status" => "running", "playback_window" => window}

    assert {:ok, @done} =
             DodoVoiceReplay.run_session(
               @args,
               bridge([running, running, @done]),
               fn _ -> flunk() end, playback_pid: self(), poll_ms: 1)

    assert_received {:dodo_playback_window, %{"replay_id" => "run", "step" => 1} = active}
    refute_received {:dodo_playback_window, _}

    mcp = fn "report_voice_playback", args ->
      assert args == %{
               "name" => "playback.started",
               "replay_id" => "run",
               "step" => 1,
               "audio_id" => "narration"
             }

      {:ok, %{"offset_ms" => 520}}
    end

    assert {:ok, %{"offset_ms" => 520}} =
             DodoVoiceReplay.report_playback(mcp, active, "playback.started", "narration")
  end

  test "a new session round interrupts a slow search and only its replacement is submitted" do
    owner = self()
    next = %{@waiting | "round_id" => "two", "calls" => [%{@call | "id" => "replacement"}]}
    mcp = bridge([@waiting, next, next, @done])

    handler = fn
      %{"id" => "first"} ->
        send(owner, {:search, self()})
        Process.sleep(:infinity)

      %{"id" => "replacement"} ->
        {:ok, %{"text" => "new answer"}}
    end

    assert {:ok, @done} = DodoVoiceReplay.run_session(@args, mcp, handler, poll_ms: 100)
    assert_received {:session_start, args}
    assert args == @args |> Map.delete("log_id") |> Map.put("tool_mode", "live")
    refute_received {:session_start, _}
    assert_received {:search, pid}
    refute Process.alive?(pid)
    assert_received {:submit, %{"round_id" => "two", "results" => [%{"id" => "replacement"}]}}
    refute_received {:submit, _}
  end

  test "a round cancelled during execution is not submitted" do
    mcp = bridge([@waiting, %{"status" => "running"}, @done])

    assert {:ok, @done} =
             DodoVoiceReplay.run_session(@args, mcp, fn _ -> {:ok, %{}} end, poll_ms: 1)

    refute_received {:submit, _}
  end

  test "a cancellation racing a submission does not abort the session or retry" do
    mcp = bridge([@waiting, @waiting, %{"status" => "running"}, @done], {:error, :stale})

    assert {:ok, @done} =
             DodoVoiceReplay.run_session(@args, mcp, fn _ -> {:ok, %{}} end, poll_ms: 100)

    assert_received {:submit, _}
    refute_received {:submit, _}
  end

  test "session submission errors on the current round are surfaced once" do
    mcp = bridge([@waiting, @waiting, @waiting], {:error, :network})

    assert {:error, {"run", :network}} =
             DodoVoiceReplay.run_session(@args, mcp, fn _ -> {:ok, %{}} end, poll_ms: 100)

    assert_received {:submit, _}
    refute_received {:submit, _}
  end

  test "timing out a session round kills its handler" do
    owner = self()

    handler = fn _ ->
      send(owner, {:handler, self()})
      Process.sleep(:infinity)
    end

    assert {:error, {"run", :timeout}} =
             DodoVoiceReplay.run_session(@args, bridge([@waiting]), handler, round_ms: 100)

    assert_received {:handler, pid}
    refute Process.alive?(pid)
    refute_received {:submit, _}
  end
end
