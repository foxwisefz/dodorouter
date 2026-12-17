defmodule DodoRouter.Proxy.VoiceListenerTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.VoiceListener, as: Listener

  @clips for id <- ["open", "repeat", "next"],
             do: %{log_id: id, pcm: :binary.copy(<<1>>, 3200), recorded_offset_ms: 0}
  @step %{"patience_ms" => 1000, "if_waiting" => "repeat", "if_answered" => "next"}
  defp listener(steps) do
    {:ok, policy} =
      Listener.validate(%{"mode" => "counterfactual", "listener" => %{"steps" => steps}}, @clips)

    {_, state, _} = Listener.start(@clips, policy)
    state
  end

  test "wait for search results before counting speech, and reset evidence at each step" do
    s = listener([Map.put(@step, "after_tool", "search"), @step])

    s =
      s
      |> Listener.audio(120, 220, 550)
      |> Listener.results([%{"name" => "lookup"}])
      |> Listener.audio(500, 600, 980)

    assert {_, _, [_, %{"branch" => "if_waiting", "simulated_audio_ms" => 0}]} =
             Listener.decide(s)

    s = s |> Listener.results([%{"name" => "search"}]) |> Listener.audio(650, 750, 1500)
    assert {_, next, [%{"log_id" => "next"}, %{"simulated_audio_ms" => 350}]} = Listener.decide(s)

    assert {_, nil, [%{"log_id" => "repeat", "offset_ms" => 2200}, %{"simulated_audio_ms" => 0}]} =
             Listener.decide(next)
  end

  test "discard queued audio on interruption, count only audio after the prompt" do
    s =
      listener([@step])
      |> Listener.audio(5, 105, 500)
      |> Listener.audio(500, 600, 1500)
      |> Listener.interrupt(780)

    assert {_, nil, [_, %{"branch" => "if_waiting", "simulated_audio_ms" => 180}]} =
             Listener.decide(s)
  end

  test "app playback is authoritative and interrupted clips contribute only elapsed time" do
    args = %{
      "mode" => "counterfactual",
      "listener" => %{"steps" => [@step, @step], "playback_source" => "application"}
    }

    assert {:ok, policy} = Listener.validate(args, @clips)
    {_, s, _} = Listener.start(@clips, policy)
    s = Listener.audio(s, 110, 110, 900)

    assert {_, _, [_, %{"simulated_audio_ms" => 0, "branch" => "if_waiting"}]} =
             Listener.decide(s)

    start = %{"step" => 1, "name" => "playback.started", "audio_id" => "story"}
    assert {:error, _} = Listener.report(s, start, 90)
    assert {:error, _} = Listener.report(s, start, 1100)
    assert {:ok, s, _} = Listener.report(s, start, 200)
    assert {:error, _} = Listener.report(s, start, 210)
    assert {:error, _} = Listener.report(s, %{start | "audio_id" => "overlap"}, 230)
    assert {:ok, s, _} = Listener.report(s, %{start | "name" => "playback.interrupted"}, 400)
    assert {:error, _} = Listener.report(s, start, 410)

    assert {_, _, [_, %{"simulated_audio_ms" => 200, "branch" => "if_waiting"}]} =
             Listener.decide(s)

    assert {:ok, s, _} = Listener.report(s, %{start | "audio_id" => "new"}, 1050)

    assert {_, next, [_, %{"simulated_audio_ms" => 250, "branch" => "if_answered"}]} =
             Listener.decide(s)

    assert {:error, _} = Listener.report(next, start, 1300)
    assert {_, nil, [_, %{"simulated_audio_ms" => 0}]} = Listener.decide(next)
  end

  test "app windows respect tool gates and cannot count discarded or model audio" do
    step = Map.put(@step, "after_tool", "lookup")

    {:ok, policy} =
      Listener.validate(
        %{
          "mode" => "counterfactual",
          "listener" => %{"playback_source" => "application", "steps" => [step]}
        },
        @clips
      )

    {_, s, _} = Listener.start(@clips, policy)
    start = %{"name" => "playback.started", "step" => 1, "audio_id" => "a"}
    assert {:error, _} = Listener.report(s, start, 110)
    s = Listener.results(s, [%{"name" => "lookup"}])
    assert {:ok, s, _} = Listener.report(s, %{start | "name" => "playback.discarded"}, 200)
    assert {:error, _} = Listener.report(s, start, 300)
    assert {:ok, s, _} = Listener.report(s, %{start | "audio_id" => "b"}, 400)
    s = Listener.interrupt(s, 420)

    assert {:ok, s, _} =
             Listener.report(s, %{start | "audio_id" => "b", "name" => "playback.completed"}, 800)

    assert {_, _, [_, %{"simulated_audio_ms" => 400}]} = Listener.decide(s)
    assert {:error, _} = Listener.report(listener([@step]), start, 200)
  end

  test "reject ambiguous, oversized and unpaid-mode overrides" do
    for args <- [
          %{"listener" => %{}},
          %{"mode" => "bad"},
          %{
            "mode" => "counterfactual",
            "listener" => %{"steps" => List.duplicate(%{@step | "patience_ms" => 60000}, 10)}
          }
        ] do
      assert {:error, _} = Listener.validate(args, @clips)
    end
  end
end
