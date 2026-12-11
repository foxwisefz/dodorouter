defmodule DodoRouter.Proxy.OpenAIRealtimeTranscript do
  @moduledoc false
  alias DodoRouter.Proxy.{OpenAIRealtimeTools, VoiceTranscript}

  # A session can last for many turns. Keep a rolling window of item links,
  # bounded transcript parts and log IDs for input ASR that completes late.
  @window 64
  @item_events ~w(conversation.item.added conversation.item.created conversation.item.done)
  @output_done ~w(response.output_audio_transcript.done response.audio_transcript.done)
  @output_delta ~w(response.output_audio_transcript.delta response.audio_transcript.delta)
  @input_done "conversation.item.input_audio_transcription.completed"
  @observed @item_events ++
              @output_done ++
              @output_delta ++
              [
                @input_done,
                "session.created",
                "session.updated",
                "response.created",
                "response.done",
                "\\"
              ]

  defguardp valid_id(id) when is_binary(id) and byte_size(id) in 1..1024

  def observe(state, data) do
    # Audio deltas are the high-volume path. An escaped key or event name still
    # takes the full parser path. Copy decoded strings so no retained ID pins
    # its frame's media payload in memory.
    with true <- String.contains?(data, @observed),
         {:ok, event} <- Jason.decode(data, strings: :copy) do
      process(state, event)
    else
      _ -> {state, []}
    end
  end

  def forwarded(state, data) do
    with true <- String.contains?(data, ["response.create", "function_call_output", "\\"]),
         {:ok, event} <- Jason.decode(data, strings: :copy) do
      process_forwarded(state, event)
    else
      _ -> {state, []}
    end
  end

  defp process_forwarded(state, %{"type" => "response.create", "response" => response})
       when is_map(response) do
    case OpenAIRealtimeTools.options(response) do
      {options, flags} when map_size(options) > 0 or flags != [] ->
        {observed, prior_flags} = get(state, :response_requests, {[], []})

        requests =
          OpenAIRealtimeTools.append({observed, Enum.uniq(prior_flags ++ flags)}, options)

        {List.keystore(state, :response_requests, 0, {:response_requests, requests}), []}

      _ ->
        {state, []}
    end
  end

  defp process_forwarded(state, %{"type" => "conversation.item.create", "item" => item}),
    do: observe_result(state, item)

  defp process_forwarded(state, _event), do: {state, []}

  defp process(state, %{"type" => type, "session" => session})
       when type in ["session.created", "session.updated"] and is_map(session) do
    {List.keystore(state, :session, 0, {:session, OpenAIRealtimeTools.options(session)}), []}
  end

  defp process(state, %{"type" => "response.created", "response" => %{"id" => id}})
       when valid_id(id) do
    {body, flags} = request_options(state)
    snapshots = get(state, :snapshots, []) |> List.keystore(id, 0, {id, {body, flags}})
    snapshots = Enum.take(snapshots, -@window)

    {state
     |> List.keydelete(:response_requests, 0)
     |> List.keystore(:snapshots, 0, {:snapshots, snapshots}), []}
  end

  defp process(state, %{"type" => type, "item" => %{"type" => "function_call_output"} = item})
       when type in @item_events, do: observe_result(state, item)

  defp process(state, %{
         "type" => type,
         "item" => %{"role" => "user", "id" => id, "content" => parts}
       })
       when type in @item_events and valid_id(id) and is_list(parts) do
    case audio_parts(parts, "input_audio", "input") do
      [] -> {state, []}
      captures -> update_input(state, id, captures)
    end
  end

  defp process(state, %{"type" => type, "item" => %{"id" => id}, "previous_item_id" => previous})
       when type in @item_events and valid_id(id) and valid_id(previous) do
    {put(state, {:previous, id}, previous), []}
  end

  defp process(state, %{
         "type" => @input_done,
         "item_id" => id,
         "content_index" => index,
         "transcript" => text
       })
       when valid_id(id) and is_integer(index) and index >= 0 and is_binary(text) and text != "" do
    update_input(state, id, [{index, VoiceTranscript.append(%{}, "input", text)}])
  end

  defp process(
         state,
         %{
           "type" => type,
           "response_id" => id,
           "output_index" => output,
           "content_index" => part
         } = event
       )
       when (type in @output_done or type in @output_delta) and valid_id(id) and
              is_integer(output) and output >= 0 and is_integer(part) and part >= 0 do
    key = {"output", id, {output, part}}
    # The terminal transcript replaces earlier deltas for the same audio part.
    {buffer, text} =
      if type in @output_done,
        do: {%{}, event["transcript"]},
        else: {get(state, key, %{}), event["delta"]}

    if is_binary(text) and (text != "" or type in @output_done),
      do: {put(state, key, VoiceTranscript.append(buffer, "output", text)), []},
      else: {state, []}
  end

  defp process(state, %{"type" => "response.done", "response" => response})
       when is_map(response) do
    if get(state, {:response, response["id"]}),
      do: {state, []},
      else: finish_response(state, response)
  end

  defp process(state, _event), do: {state, []}

  defp observe_result(
         state,
         %{"type" => "function_call_output", "call_id" => id, "output" => output} = item
       )
       when valid_id(id) and is_binary(output) do
    result = OpenAIRealtimeTools.result(item)

    case get(state, {:call, id}) do
      {:logged, log_id} ->
        {put(state, {:call, id}, :finished), [{:tool_result, %{log_id: log_id, result: result}}]}

      :finished ->
        {state, []}

      _ ->
        {put(state, {:call, id}, {:pending, result}), []}
    end
  end

  defp observe_result(state, _item), do: {state, []}

  defp finish_response(state, response) do
    id = response["id"]
    output = if is_list(response["output"]), do: response["output"], else: []

    # conversation.item.added identifies the item immediately preceding the
    # first output of this response. Out-of-band responses have no such link.
    input_id =
      case {response, output} do
        {%{"conversation_id" => nil}, _} -> nil
        {_, [%{"id" => first} | _]} -> get(state, {:previous, first})
        _ -> nil
      end

    finals =
      for {%{"type" => "message", "role" => "assistant", "content" => parts}, i} <-
            Enum.with_index(output),
          is_list(parts),
          {j, capture} <- audio_parts(parts, ["audio", "output_audio"], "output"),
          do: {{i, j}, capture}

    {input, input_flags} = assemble(state, "input", input_id)
    {reply, output_flags} = assemble(state, "output", id, finals)
    log_id = Ecto.UUID.generate()

    {calls, call_flags} = OpenAIRealtimeTools.calls(output)
    {state, {body, option_flags}} = finish_options(state, id)

    {state, results, result_flags} =
      Enum.reduce(calls, {state, [], []}, fn call, {state, results, flags} = acc ->
        case call["call_id"] do
          call_id when valid_id(call_id) ->
            case get(state, {:call, call_id}) do
              {:pending, {result, extra}} ->
                {results, flags} =
                  OpenAIRealtimeTools.append({results, Enum.uniq(flags ++ extra)}, result)

                {put(state, {:call, call_id}, :finished), results, flags}

              _ ->
                {put(state, {:call, call_id}, {:logged, log_id}), results, flags}
            end

          _ ->
            acc
        end
      end)

    report = %{
      response:
        response
        |> Map.take(["id", "usage", "status"])
        |> put_nonempty("tool_calls", calls)
        |> put_nonempty("tool_results", results),
      request_body: body,
      capture:
        {Map.merge(input, reply),
         Enum.uniq(input_flags ++ output_flags ++ call_flags ++ result_flags ++ option_flags)},
      log_id: log_id
    }

    state = Enum.reject(state, &match?({{"output", ^id, _}, _}, &1))
    state = if valid_id(id), do: put(state, {:response, id}, {input_id, log_id}), else: state
    {state, [{:response_done, report}]}
  end

  defp finish_options(state, id) do
    case get(state, :snapshots) do
      nil ->
        # Some compatible providers only send a terminal response event.
        {List.keydelete(state, :response_requests, 0), request_options(state)}

      snapshots ->
        # An evicted response must never inherit a newer session configuration.
        {snapshot, rest} =
          List.keytake(snapshots, id, 0) || {{id, {nil, ["realtime_tools_truncated"]}}, snapshots}

        {List.keystore(state, :snapshots, 0, {:snapshots, rest}), elem(snapshot, 1)}
    end
  end

  defp request_options(state) do
    {session, flags} = get(state, :session, {%{}, []})
    {requests, request_flags} = get(state, :response_requests, {[], []})
    body = %{} |> put_nonempty("session", session) |> put_nonempty("response_create", requests)
    {if(map_size(body) > 0, do: Jason.encode!(body)), Enum.uniq(flags ++ request_flags)}
  end

  defp put_nonempty(map, _, value) when value in [%{}, []], do: map
  defp put_nonempty(map, key, value), do: Map.put(map, key, value)

  defp audio_parts(parts, types, speaker) do
    for {%{"type" => type, "transcript" => text}, i} <- Enum.with_index(parts),
        type in List.wrap(types) and is_binary(text) and (speaker == "output" or text != ""),
        do: {i, VoiceTranscript.append(%{}, speaker, text)}
  end

  defp update_input(state, item_id, parts) do
    state =
      Enum.reduce(parts, state, fn {i, part}, acc -> put(acc, {"input", item_id, i}, part) end)

    reports =
      for {{:response, _}, {^item_id, log_id}} <- state do
        {%{"input" => text}, flags} = assemble(state, "input", item_id)
        {:input_transcript, %{log_id: log_id, text: text, flags: flags}}
      end

    {state, reports}
  end

  # A response.done can contain the same final text as a transcript event.
  # Prefer each terminal content part, then join distinct parts in wire index order.
  defp assemble(state, speaker, id, finals \\ []) do
    streamed = for {{^speaker, ^id, index}, part} <- state, into: %{}, do: {index, part}

    {buffer, flags} =
      streamed
      |> Map.merge(Map.new(finals))
      |> Enum.reject(fn {_, capture} -> capture == %{} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({%{}, []}, fn {_index, part}, {buffer, flags} ->
        {text, part_flags} = VoiceTranscript.finish(part)
        buffer = if buffer == %{}, do: buffer, else: VoiceTranscript.append(buffer, speaker, "\n")
        {VoiceTranscript.append(buffer, speaker, text[speaker]), part_flags ++ flags}
      end)

    {text, joined_flags} = VoiceTranscript.finish(buffer)
    {text, Enum.uniq(joined_flags ++ flags)}
  end

  defp put(state, key, value) do
    {persistent, rolling} =
      Enum.split_with(state, fn {k, _} -> k in [:session, :response_requests, :snapshots] end)

    persistent ++ Enum.take([{key, value} | List.keydelete(rolling, key, 0)], @window)
  end

  defp get(state, key, default \\ nil) do
    case List.keyfind(state, key, 0) do
      {^key, value} -> value
      nil -> default
    end
  end
end
