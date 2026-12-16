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
