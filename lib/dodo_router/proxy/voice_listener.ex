defmodule DodoRouter.Proxy.VoiceListener do
  @moduledoc """
  A bounded listener scenario. Only the opening clip is unconditional.
  Each decision uses the candidate audio that could have played by the
  deadline, never the historical assistant response or future frames.
  """
  @error "Supply counterfactual listener steps with patience_ms and saved microphone log IDs from this session. Limit the longest path to ten minutes."

  def validate(args, clips) do
    case {Map.get(args, "mode", "historical"), Map.fetch(args, "listener")} do
      {"historical", :error} ->
        {:ok, nil}

      {"counterfactual", {:ok, %{"steps" => steps} = policy}}
      when is_list(steps) and length(steps) in 1..32 ->
        durations = Map.new(clips, &{&1.log_id, duration(&1)})
        policy = Map.merge(%{"playback_delay_ms" => 100, "minimum_audio_ms" => 250}, policy)

        if map_size(policy) == 3 and policy["playback_delay_ms"] in 0..5000 and
             policy["minimum_audio_ms"] in 1..10000 and
             Enum.all?(steps, &valid_step?(&1, durations)) and
             duration(hd(clips)) + Enum.sum(Enum.map(steps, &cost(&1, durations))) <= 600_000 do
          {:ok, policy}
        else
          {:error, @error}
        end

      _ ->
        {:error, @error}
    end
  end

  defp valid_step?(%{"patience_ms" => ms} = step, clips) when ms in 100..60_000 do
    branches = Map.take(step, ~w(if_waiting if_answered))
    tool = Map.get(step, "after_tool", "any")

    is_binary(tool) and byte_size(tool) in 1..255 and
      map_size(Map.drop(step, ~w(patience_ms if_waiting if_answered after_tool))) == 0 and
      map_size(branches) > 0 and Enum.all?(branches, fn {_, id} -> Map.has_key?(clips, id) end)
  end

  defp valid_step?(_, _), do: false

  defp cost(step, durations) do
    step["patience_ms"] +
      max(Map.get(durations, step["if_waiting"], 0), Map.get(durations, step["if_answered"], 0))
  end

  defp duration(clip), do: div(byte_size(clip.pcm) + 31, 32)

  def start(clips, policy) do
    listener = %{clips: Map.new(clips, &{&1.log_id, &1}), steps: policy["steps"], policy: policy}
    schedule(listener, hd(clips), 0)
  end

  defp schedule(listener, clip, at) do
    marker = %{
      "type" => "microphone",
      "offset_ms" => at,
      "recorded_offset_ms" => clip.recorded_offset_ms,
      "duration_ms" => duration(clip),
      "log_id" => clip.log_id,
      "evidence" => if(at == 0, do: "observed", else: "simulated")
    }

    {wait, next} =
      case listener.steps do
        [] ->
          {1000, nil}

        [step | rest] ->
          wait = step["patience_ms"]
          end_ms = at + duration(clip)

          {wait,
           Map.merge(listener, %{
             step: step,
             steps: rest,
             from: end_ms,
             deadline: end_ms + wait,
             intervals: [],
             played: 0,
             eligible: is_nil(step["after_tool"])
           })}
      end

    padding = (duration(clip) + wait) * 32 - byte_size(clip.pcm)
    {clip.pcm <> :binary.copy(<<0>>, padding), next, marker}
  end

  def results(nil, _), do: nil

  def results(listener, replies) do
    if Enum.any?(replies, &(&1["name"] == listener.step["after_tool"])),
      do: %{listener | eligible: true},
      else: listener
  end

  def audio(%{eligible: true} = listener, at, start, stop)
      when at >= listener.from and start < listener.deadline do
    %{listener | intervals: [{start, stop} | listener.intervals]}
  end

  def audio(listener, _, _, _), do: listener

  def interrupt(nil, _), do: nil
  def interrupt(listener, at), do: %{listener | played: played(listener, at), intervals: []}

  defp played(listener, at) do
    Enum.reduce(listener.intervals, listener.played, fn {start, stop}, acc ->
      acc + max(0, min(stop, min(at, listener.deadline)) - start)
    end)
  end

  def decide(listener) do
    at = listener.deadline
    ms = trunc(played(listener, at))
    branch = if ms >= listener.policy["minimum_audio_ms"], do: "if_answered", else: "if_waiting"
    id = listener.step[branch]

    decision = %{
      "type" => "listener_decision",
      "evidence" => "simulated",
      "offset_ms" => at,
      "branch" => branch,
      "log_id" => id,
      "simulated_audio_ms" => ms,
      "patience_ms" => listener.step["patience_ms"],
      "after_tool" => listener.step["after_tool"],
      "tool_condition_met" => listener.eligible
    }

    if id do
      {pcm, next, marker} = schedule(listener, Map.fetch!(listener.clips, id), at)
      {pcm, next, [marker, decision]}
    else
      {:binary.copy(<<0>>, 32_000), nil, [decision]}
    end
  end
end
