defmodule DodoRouter.Traces.ApplicationRun do
  @moduledoc "Score locally produced simulations against an exact snapshot of the authorized conversation."
  alias DodoRouter.{Repo, Traces.Experiment, Traces.Timeline}
  @modes ~w(deterministic counterfactual)

  def digest(trace) do
    trace
    |> :erlang.term_to_binary([:deterministic])
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def save(scope, routers, args) do
    session = args["session_id"]
    name = args["name"]
    adapter = args["adapter"]
    candidate = args["candidate"]
    opts = [router_ids: Enum.map(routers, & &1.id), bodies: true, dashboard: false]

    with true <- text?(name, 120) and text?(adapter, 120) and text?(session, 255),
         true <- valid?(candidate, session),
         {:ok, source} <- Timeline.fetch(scope, session, opts),
         :current <-
           if(!source.truncated and args["source_digest"] == digest(source),
             do: :current,
             else: :stale
           ) do
      ids = for r <- routers, r.slug in source.routers, do: r.id

      original =
        Enum.map(source.events, fn e -> Map.new(e, fn {k, v} -> {Atom.to_string(k), v} end) end)

      observed = metrics(original)
      alternative = metrics(candidate["events"])

      result = %{
        "source_digest" => args["source_digest"],
        "origin" => "external_simulation",
        "comparison" => compare(observed, alternative),
        "lost_playback" =>
          observed["first_playback_ms"] != nil and alternative["first_playback_ms"] == nil
      }

      row =
        Repo.insert!(%Experiment{
          user_id: scope.user.id,
          router_ids: ids,
          session_id: session,
          name: name,
          model: adapter,
          mode: candidate["mode"],
          result: result
        })

      {:ok, %{id: row.id, mode: row.mode, result: result},
       %{target_type: "session", target_id: session}}
    else
      :stale ->
        {:error,
         "The source changed or is incomplete. Obtain a complete replay_session export and rerun."}

      {:error, _} = error ->
        error

      _ ->
        {:error,
         "Provide a name, adapter and complete whole-session candidate with unique timed events."}
    end
  end

  def compare_runs(scope, ids, id, other) do
    with {:ok, a} <- Experiment.get(scope, ids, id),
         {:ok, b} <- Experiment.get(scope, ids, other),
         true <-
           a.mode in @modes and a.mode == b.mode and
             a.result["source_digest"] == b.result["source_digest"] do
      scores = fn run ->
        Map.new(run.result["comparison"], fn {k, v} -> {k, v["alternative"]} end)
      end

      {:ok,
       %{
         baseline: a.name,
         candidate: b.name,
         mode: a.mode,
         session_id: a.session_id,
         comparison: compare(scores.(a), scores.(b)),
         lost_playback:
           scores.(a)["first_playback_ms"] != nil and scores.(b)["first_playback_ms"] == nil
       }}
    else
      _ ->
        {:error,
         "Choose two accessible application experiments with the same source and replay mode."}
    end
  end

  defp text?(x, n),
    do:
      is_binary(x) and byte_size(x) <= n and String.trim(x) != "" and
        not String.contains?(x, <<0>>)

  defp valid?(%{"session_id" => session, "mode" => mode, "events" => events} = candidate, session)
       when mode in @modes and is_list(events) and length(events) in 1..10000 do
    candidate["truncated"] in [nil, false] and is_nil(candidate["next_offset"]) and
      candidate["fork_at_ms"] in [nil, 0] and
      Enum.all?(events, fn
        %{"id" => id, "name" => name, "offset_ms" => ms} = e ->
          duration = Map.get(e, "duration_ms", 0)

          text?(id, 512) and text?(name, 255) and is_integer(ms) and ms >= 0 and
            is_integer(duration) and duration >= 0 and ms + duration <= 86_400_000 and
            (is_nil(e["attributes"]) or is_map(e["attributes"]))

        _ ->
          false
      end) and MapSet.size(MapSet.new(events, & &1["id"])) == length(events)
  end

  defp valid?(_, _), do: false

  defp compare(a, b) do
    Map.new(a, fn {key, v} ->
      other = b[key]

      {key,
       %{
         observed: v,
         alternative: other,
         delta: if(is_number(v) and is_number(other), do: other - v)
       }}
    end)
  end

  defp metrics(events) do
    ordered = Enum.sort_by(events, & &1["offset_ms"])

    {_, _, first, longest} =
      Enum.reduce(ordered, {MapSet.new(), 0, nil, nil}, fn e,
                                                           {active, quiet, first, longest} = acc ->
        at = e["offset_ms"]
        segment = get_in(e, ["attributes", "audio_id"]) || e["request_id"] || e["id"]

        case e["name"] do
          "playback.started" ->
            wait = if MapSet.size(active) == 0, do: max(longest || 0, at - quiet), else: longest
            {MapSet.put(active, segment), quiet, first || at, wait}

          name when name in ["playback.completed", "playback.interrupted"] ->
            left = MapSet.delete(active, segment)

            {left,
             if(MapSet.member?(active, segment) and MapSet.size(left) == 0, do: at, else: quiet),
             first, longest}

          _ ->
            acc
        end
      end)

    counts = Enum.frequencies_by(events, & &1["name"])

    %{
      "first_playback_ms" => first,
      "longest_silence_ms" => longest,
      "interruptions" => counts["playback.interrupted"] || 0,
      "discarded" => counts["playback.discarded"] || 0,
      "repeated_requests" => counts["user.repeated"] || 0,
      "writer_cancellations" => counts["story.generation.cancelled"] || 0,
      "discarded_words" => total(events, "playback.discarded", "discarded_words", 0),
      "cost_usd" => total(events, "request", "cost_usd", nil)
    }
  end

  defp total(events, name, key, empty) do
    values = for e <- events, e["name"] == name, do: get_in(e, ["attributes", key])

    cond do
      values == [] -> empty
      Enum.all?(values, &(is_number(&1) and &1 >= 0 and &1 <= 1_000_000_000)) -> Enum.sum(values)
      true -> nil
    end
  end
end
