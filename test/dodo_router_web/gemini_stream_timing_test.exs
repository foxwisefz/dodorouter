defmodule DodoRouterWeb.GeminiStreamTimingTest do
  use ExUnit.Case, async: true
  alias DodoRouterWeb.GeminiStreamTiming, as: Timing

  test "non-turn writes do not shift samples, and failed writes stay distinguishable" do
    t = Timing.new(nil) |> Timing.skip()
    part = %{"inline_data" => %{"mime_type" => "audio/pcm;rate=16000", "data" => "AAE="}}
    content = %{"model_turn" => %{"parts" => [part, part]}, "interrupted" => true}
    t = Timing.frame(t, content, 100, true) |> Timing.finish(&send(self(), &1))
    state = %{timing: %{t | arrival: t.origin, queue: 3}}
    {:push, _, state} = Timing.dispatch({:push, [:setup, :reply], state})

    for event <- [:send, :send_error] do
      :telemetry.execute([:thousand_island, :connection, event], %{data: "private"}, %{})
    end

    Timing.flush(state)
    assert_receive %{frames: [row], columns: columns}

    assert %{
             "send" => "error",
             "audio_us" => 125,
             "pending_bytes" => nil,
             "interrupted" => true,
             "queue_in" => 3
           } = Map.new(Enum.zip(columns, row))
  end

  test "a long turn retains the terminal frame and identifies omitted samples" do
    state = Timing.begin_batch(%{timing: Timing.new(nil)})
    t = Enum.reduce(1..4097, state.timing, fn _, t -> Timing.frame(t, %{}, 42, false) end)
    t = Timing.frame(t, %{}, 1, true) |> Timing.finish(&send(self(), &1))
    {:stop, _, _, state} = Timing.dispatch({:stop, :normal, {1011, ""}, %{state | timing: t}})
    Timing.flush(state)
    assert_receive %{frames: frames, dropped: 2}
    assert length(frames) == 4096
    assert [4098, _, nil, nil, "unknown" | _] = List.last(frames)
  end
end
