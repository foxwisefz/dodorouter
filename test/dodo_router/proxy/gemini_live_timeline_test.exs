defmodule DodoRouter.Proxy.GeminiLiveTimelineTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.GeminiLiveTimeline

  test "large function results respect the shared timeline budget" do
    response = %{"id" => "c", "response" => %{"data" => String.duplicate("x", 65_536)}}

    timeline =
      GeminiLiveTimeline.forwarded(%GeminiLiveTimeline{}, %{
        "toolResponse" => %{"functionResponses" => [response]}
      })

    assert {[%{"type" => "turn_completed"}], ["timeline_truncated"]} =
             GeminiLiveTimeline.finish(timeline, GeminiLiveTimeline.clock())
  end

  test "many small text inputs leave room for the first audio and completion markers" do
    turns = [
      %{"parts" => for(i <- 1..130, do: %{"text" => "item #{i}"})}
    ]

    timeline =
      GeminiLiveTimeline.forwarded(%GeminiLiveTimeline{}, %{
        "client_content" => %{"turns" => turns, "turn_complete" => true}
      })

    parts = [
      %{"inline_data" => %{"mime_type" => "image/png", "data" => "image"}},
      %{"inline_data" => %{"mime_type" => "audio/pcm", "data" => ""}}
    ]

    at = GeminiLiveTimeline.clock()

    timeline =
      GeminiLiveTimeline.received(timeline, %{"model_turn" => %{"parts" => parts}}, nil, nil, at)

    refute timeline.audio?

    content = %{
      "model_turn" => %{
        "parts" => [%{"inline_data" => %{"mime_type" => "audio/pcm", "data" => "audio"}}]
      }
    }

    {events, flags} =
      timeline
      |> GeminiLiveTimeline.received(content, nil, nil, at)
      |> GeminiLiveTimeline.received(content, nil, nil, at)
      |> GeminiLiveTimeline.finish(at)

    assert flags == ["timeline_truncated"]
    {text, markers} = Enum.split_while(events, &(&1["type"] == "text_forwarded"))
    assert Enum.map(text, & &1["text"]) == Enum.map(1..128, &"item #{&1}")
    assert Enum.all?(text, &(&1["turn_complete"] == true))
    assert Enum.map(markers, & &1["type"]) == ["first_reply_audio", "turn_completed"]
  end
end
