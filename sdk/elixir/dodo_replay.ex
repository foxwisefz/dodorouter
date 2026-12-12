defmodule DodoReplay do
  @moduledoc """
  Local replay driver. The adapter wraps a real application transition function.
  Effects are data. Only exact provider fixtures can satisfy provider calls.
  """
  @type action ::
          {:provider, term(), String.t(), map()}
          | {:timer | :simulate, term(), non_neg_integer(), String.t(), map()}
          | {:cancel, term()}
          | {:emit, String.t(), String.t(), map()}
  @callback init(map()) :: term()
  @callback input?(map()) :: boolean()
  @callback handle_event(map(), term(), non_neg_integer()) :: {term(), [action()]}

  @limit 10_000
  @max_ms 86_400_000

  def run!(request, adapter) do
    trace = request["trace"]
    mode = request["mode"]

    unless mode in ["deterministic", "counterfactual"] and is_map(trace) and
             is_binary(trace["session_id"]) and trace["session_id"] != "" and
             is_list(trace["events"]) and
             is_nil(trace["next_offset"]) and trace["truncated"] in [nil, false] do
      raise ArgumentError, "expected a complete trace and deterministic or counterfactual mode"
    end

    unless Enum.all?(trace["events"], &is_map/1) and is_map(Map.get(request, "overrides", %{})) and
             is_list(Map.get(request, "fixtures", [])) do
      raise ArgumentError, "invalid events, overrides or fixtures"
    end

    inputs =
      trace["events"]
      |> Enum.filter(&adapter.input?/1)
      |> Enum.sort_by(& &1["offset_ms"])

    if inputs == [], do: raise(ArgumentError, "no matching inputs")
    inputs = if mode == "deterministic", do: inputs, else: Enum.take(inputs, 1)

    fixtures =
      request
      |> Map.get("fixtures", [])
      |> Enum.group_by(fn
        %{"provider" => name, "input" => input, "output" => output, "latency_ms" => ms}
        when is_binary(name) and is_map(input) and is_map(output) and ms in 0..@max_ms ->
          {name, input}

        _ ->
          raise ArgumentError, "invalid provider fixture"
      end)

    state = %{
      adapter: adapter,
      app: adapter.init(Map.get(request, "overrides", %{})),
      mode: mode,
      fixtures: fixtures,
      queue: :gb_trees.empty(),
      keys: %{},
      now: 0,
      events: [],
      seq: 0,
      cause: nil,
      ids: MapSet.new(inputs, & &1["id"])
    }

    if MapSet.size(state.ids) != length(inputs), do: raise(ArgumentError, "duplicate input ID")

    final =
      inputs
      |> Enum.reduce(state, fn input, s ->
        unless is_binary(input["id"]) and input["id"] != "",
          do: raise(ArgumentError, "missing input ID")

        event =
          input
          |> Map.take(~w(id name offset_ms attributes track request_id span_id parent_span_id))
          |> Map.put("evidence", "observed")
          |> Map.put_new("attributes", %{})
          |> Map.put_new("track", "application")

        enqueue(s, nil, input["offset_ms"], 0, event)
      end)
      |> drain()

    %{
      "original" => trace,
      "candidate" => %{
        "session_id" => trace["session_id"],
        "mode" => mode,
        "events" => Enum.reverse(final.events),
        "duration_ms" => final.now
      }
    }
  end

  defp drain(s) do
    if :gb_trees.is_empty(s.queue) do
      s
    else
      {{now, _, _}, {key, event}, queue} = :gb_trees.take_smallest(s.queue)
      {app, actions} = s.adapter.handle_event(event, s.app, now)

      next = %{
        s
        | app: app,
          now: now,
          cause: event["id"],
          events: [event | s.events],
          queue: queue,
          keys: Map.delete(s.keys, key)
      }

      actions |> Enum.reduce(next, &perform/2) |> drain()
    end
  end

  defp perform({:cancel, key}, s) do
    case Map.pop(s.keys, key) do
      {nil, _} -> s
      {index, keys} -> %{s | keys: keys, queue: :gb_trees.delete(index, s.queue)}
    end
  end

  defp perform({:emit, name, track, attrs}, s) do
    event = generated(s, s.now, name, track, attrs)
    %{s | events: [event | s.events], seq: next_seq(s)}
  end

  defp perform({:provider, key, name, input}, s) when is_binary(name) and is_map(input) do
    case Map.get(s.fixtures, {name, input}) do
      [%{"latency_ms" => ms, "output" => output} | rest] when is_map(output) ->
        updated = %{s | fixtures: Map.put(s.fixtures, {name, input}, rest)}
        attributes = %{"output" => output, "latency_ms" => ms}
        attributes = if is_binary(key), do: Map.put(attributes, "key", key), else: attributes
        schedule(updated, key, ms, name <> ".completed", "model", attributes)

      _ ->
        raise ArgumentError, "missing fixture for #{name} with matching input"
    end
  end

  defp perform({:simulate, _, _, _, _}, %{mode: "deterministic"} = s), do: s

  defp perform({kind, key, delay, name, attrs}, s) when kind in [:timer, :simulate] do
    schedule(
      s,
      key,
      delay,
      name,
      if(kind == :simulate, do: "microphone", else: "application"),
      attrs
    )
  end

  defp schedule(s, key, delay, name, track, attrs) do
    if is_nil(key) or Map.has_key?(s.keys, key),
      do: raise(ArgumentError, "use distinct non-nil timer keys")

    unless delay in 0..@max_ms, do: raise(ArgumentError, "invalid delay")
    at = s.now + delay
    enqueue(s, key, at, 1, generated(s, at, name, track, attrs))
  end

  defp generated(s, at, name, track, attrs) when is_binary(name) and is_map(attrs) do
    id = "replay:#{s.seq}"
    if MapSet.member?(s.ids, id), do: raise(ArgumentError, "reserved replay ID collision")

    %{
      "id" => id,
      "name" => name,
      "track" => track,
      "attributes" => attrs,
      "offset_ms" => at,
      "cause_id" => s.cause,
      "evidence" => "simulated"
    }
  end

  defp enqueue(s, key, at, priority, event) do
    unless at in 0..@max_ms, do: raise(ArgumentError, "invalid replay timestamp")
    # Recorded inputs win ties. Insertion sequence orders all other simultaneous work.
    index = {at, priority, s.seq}
    keys = if is_nil(key), do: s.keys, else: Map.put(s.keys, key, index)
    %{s | keys: keys, seq: next_seq(s), queue: :gb_trees.insert(index, {key, event}, s.queue)}
  end

  defp next_seq(%{seq: n}) when n < @limit, do: n + 1
  defp next_seq(_), do: raise(ArgumentError, "replay event limit reached")
end
