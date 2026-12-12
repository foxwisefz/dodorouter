ExUnit.start()
Code.require_file("dodo_replay.ex", __DIR__)
Code.require_file("walkbot_adapter.ex", __DIR__)

defmodule DodoReplayTest do
  use ExUnit.Case, async: true
  @example Path.join(__DIR__, "example.json") |> File.read!() |> JSON.decode!()

  defp events(mode, cancel, overrides \\ %{}) do
    request = %{
      @example
      | "mode" => mode,
        "overrides" => Map.put(overrides, "cancel_on_speech", cancel)
    }

    WalkbotAdapter.replay!(request)["candidate"]["events"]
  end

  defp times(events, name), do: for(e <- events, e["name"] == name, do: e["offset_ms"])

  test "fixed inputs reproduce the baseline and changing the policy keeps recorded follow-ups" do
    baseline = events("deterministic", true)
    assert baseline == events("deterministic", true)
    assert times(baseline, "playback.started") == [7300]
    candidate = events("deterministic", false)
    assert times(candidate, "playback.started") == [3300]
    assert times(candidate, "story.requested") == [0, 4000]
    assert times(candidate, "story.generation.cancelled") == []
    assert times(candidate, "user.repeated") == []
  end

  test "simulated listeners repeat only while waiting and react to earlier answers" do
    baseline = events("counterfactual", true)
    assert times(baseline, "playback.started") == [7300]
    assert times(baseline, "user.repeated") == [4000]
    early = events("counterfactual", false)
    assert times(early, "user.repeated") == []
    assert times(early, "story.requested") == [0]
    assert times(early, "speech.detected") == [3000]
    assert Enum.all?(tl(early), &(&1["evidence"] == "simulated"))

    assert times(events("counterfactual", true, %{"patience_ms" => 3500}), "speech.detected") ==
             []
  end

  test "at equal times, recorded input beats scheduled provider completion" do
    trace = put_in(@example, ["overrides", "cancel_on_speech"], true)

    trace =
      update_in(
        trace,
        ["trace", "events"],
        &List.update_at(&1, 1, fn e -> %{e | "offset_ms" => 2800} end)
      )

    assert times(WalkbotAdapter.replay!(trace)["candidate"]["events"], "writer.completed") == [
             6800
           ]
  end

  test "fixtures match exact inputs and are consumed even when cancelled" do
    request =
      Map.put(@example, "fixtures", [
        %{"provider" => "writer", "input" => %{}, "latency_ms" => 1, "output" => %{}}
      ])

    assert_raise ArgumentError, ~r/missing fixture.*writer/, fn ->
      WalkbotAdapter.replay!(request)
    end

    request = Map.put(@example, "fixtures", Enum.take(WalkbotAdapter.fixtures(), 2))

    assert_raise ArgumentError, ~r/missing fixture.*writer/, fn ->
      WalkbotAdapter.replay!(put_in(request, ["overrides", "cancel_on_speech"], true))
    end
  end

  test "faster fixtures can remove simulated interruptions but preserve recorded ones" do
    fixtures = List.update_at(WalkbotAdapter.fixtures(), 0, &Map.put(&1, "latency_ms", 2200))
    request = Map.put(@example, "fixtures", fixtures)
    fixed = WalkbotAdapter.replay!(request)["candidate"]["events"]
    assert times(fixed, "speech.detected") == [3000]
    assert times(fixed, "playback.interrupted") == [3000]
    assert times(fixed, "story.requested") == [0, 4000]

    simulated =
      WalkbotAdapter.replay!(%{request | "mode" => "counterfactual"})["candidate"]["events"]

    assert times(simulated, "playback.started") == [2700]
    assert times(simulated, "speech.detected") == []
    assert times(simulated, "playback.completed") == [4700]
  end

  test "reject partial and invalid inputs" do
    for request <- [
          put_in(@example, ["trace", "next_offset"], 10),
          put_in(@example, ["trace", "truncated"], true),
          %{@example | "mode" => "unsafe"}
        ] do
      assert_raise ArgumentError, fn -> WalkbotAdapter.replay!(request) end
    end
  end
end
