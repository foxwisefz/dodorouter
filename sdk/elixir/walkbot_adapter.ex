defmodule WalkbotAdapter do
  @moduledoc "Synthetic interruption scenario. Replace the transitions with Walkbot's own reducer."
  @behaviour DodoReplay

  def fixtures do
    text = "The owl fell asleep."

    List.duplicate(
      [
        %{
          "provider" => "writer",
          "input" => %{"topic" => "owl"},
          "output" => %{"text" => text},
          "latency_ms" => 2800
        },
        %{
          "provider" => "synthesis",
          "input" => %{"text" => text},
          "output" => %{"duration_ms" => 2000},
          "latency_ms" => 500
        }
      ],
      2
    )
    |> List.flatten()
  end

  def replay!(request),
    do: DodoReplay.run!(Map.put_new(request, "fixtures", fixtures()), __MODULE__)

  @impl true
  def init(opts) do
    cancel = Map.get(opts, "cancel_on_speech", true)
    patience = Map.get(opts, "patience_ms", 3000)

    unless is_boolean(cancel) and patience in 0..86_400_000,
      do: raise(ArgumentError, "invalid overrides")

    %{cancel: cancel, patience: patience, phase: :idle, first: true, topic: "owl", playing: nil}
  end

  @impl true
  def input?(event), do: event["name"] in ["story.requested", "speech.detected"]

  @impl true
  def handle_event(%{"name" => "story.requested", "attributes" => attrs}, %{phase: :idle} = s, _) do
    topic = Map.get(attrs, "topic", s.topic)

    listener =
      if s.first, do: [{:simulate, :patience, s.patience, "speech.detected", %{}}], else: []

    {%{s | topic: topic, phase: :pending, first: false},
     listener ++ [{:provider, :job, "writer", %{"topic" => topic}}]}
  end

  def handle_event(
        %{"name" => "writer.completed", "attributes" => %{"output" => %{"text" => text}}},
        s,
        _
      ) do
    {s,
     [
       {:emit, "story.sentence.ready", "writing", %{"text" => text}},
       {:provider, :job, "synthesis", %{"text" => text}}
     ]}
  end

  def handle_event(
        %{
          "name" => "synthesis.completed",
          "attributes" => %{"output" => %{"duration_ms" => ms}},
          "id" => id
        },
        s,
        now
      ) do
    {%{s | phase: :playing, playing: {id, now}},
     [
       {:cancel, :patience},
       {:cancel, :repeat},
       {:emit, "playback.started", "playback", %{"audio_id" => id, "position_ms" => 0}},
       {:timer, :end, ms, "playback.completed", %{"audio_id" => id, "position_ms" => ms}}
     ]}
  end

  def handle_event(
        %{"name" => "speech.detected"},
        %{phase: :playing, playing: {id, start}} = s,
        now
      ) do
    {%{s | phase: :idle},
     [
       {:cancel, :end},
       {:emit, "playback.interrupted", "playback",
        %{"audio_id" => id, "position_ms" => now - start}}
     ]}
  end

  def handle_event(%{"name" => "speech.detected"}, %{phase: :pending} = s, _) do
    repeat = {:simulate, :repeat, 1000, "user.repeated", %{}}

    if s.cancel do
      {%{s | phase: :idle},
       [
         {:cancel, :job},
         {:emit, "story.generation.cancelled", "writing", %{"reason" => "speech_detected"}},
         repeat
       ]}
    else
      {s, [repeat]}
    end
  end

  def handle_event(%{"name" => "user.repeated"}, s, _),
    do: {s, [{:simulate, :new_story, 0, "story.requested", %{"topic" => s.topic}}]}

  def handle_event(%{"name" => "playback.completed"}, s, _), do: {%{s | phase: :idle}, []}

  def handle_event(%{"name" => name}, _, _)
      when name in ["writer.completed", "synthesis.completed"],
      do: raise(ArgumentError, "invalid fixture output for #{name}")

  def handle_event(_, s, _), do: {s, []}
end
