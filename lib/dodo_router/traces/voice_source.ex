defmodule DodoRouter.Traces.VoiceSource do
  @moduledoc "Build a single turn with history or a continuous microphone source from Gemini Live."
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Logs.VoiceClip, Repo, Routers.Router}

  @history_limit 100
  @history_bytes 512 * 1024

  def load(%Scope{user: user} = scope, session_id, log_id, allowed)
      when is_binary(session_id) and session_id != "" and is_list(allowed) do
    originals =
      from l in originals(user, session_id, allowed), where: l.final_provider == "google"

    with {:ok, id} <- Ecto.UUID.cast(log_id),
         %RequestLog{} = log <- Repo.one(from l in originals, where: l.id == ^id),
         %{"audio_capture" => %{"input" => "saved"}} = body <- decode(log.response_body),
         {:ok, pcm} <- pcm(VoiceClip.get(scope, id, "input")) do
      {history, warnings} = history(originals, log)
      {tools, missing?} = tools(body)
      setup = decode(log.request_body)["setup"]

      warnings =
        warnings
        |> warn(not is_map(setup), "This turn has no recorded setup.")
        |> warn(missing?, "Some tool calls have no complete matching result.")
        |> warn((log.truncation_flags || []) != [], "Parts of the selected turn were truncated.")

      {:ok,
       %{
         log: log,
         pcm: pcm,
         history: history,
         setup: if(is_map(setup), do: setup, else: %{}),
         tools: tools,
         warnings: warnings
       }}
    else
      _ ->
        {:error,
         "Choose an original Gemini Live turn with complete saved 16 kHz microphone audio in this conversation."}
    end
  end

  def load(_, _, _, _), do: {:error, "Choose a conversation and a Gemini Live turn."}

  defp originals(user, session_id, allowed) do
    from l in RequestLog,
      join: r in Router,
      on: r.id == l.router_id,
      where:
        r.user_id == ^user.id and l.router_id in ^allowed and l.session_id == ^session_id and
          l.call_type == "realtime" and l.final_provider in ["google", "openai"] and
          is_nil(l.replayed_from_id) and l.traffic_type == "proxy"
  end

  @max_turns 512
  @max_ms 600_000
  @invalid "Choose a complete Live voice session with timed, saved 16 kHz microphone clips from one router and listener."

  def load_session(%Scope{user: user}, session_id, allowed)
      when is_binary(session_id) and session_id != "" and is_list(allowed) do
    query =
      from l in originals(user, session_id, allowed),
        left_join: c in VoiceClip,
        on: c.log_id == l.id and c.side == "input",
        order_by: [asc_nulls_last: c.started_at_ms, asc: l.id],
        limit: @max_turns + 1,
        select: {l, c.started_at_ms, c.wav}

    # Read bounded batches so oversized sessions fail before loading all WAVs.
    Repo.transact(fn ->
      initial = %{clips: [], first: nil, origin: nil, next: 0, max_shift: 0}

      query
      |> Repo.stream(max_rows: 8)
      |> Stream.with_index()
      |> Enum.reduce_while(initial, &add_clip/2)
      |> session_source()
    end)
  end

  def load_session(_, _, _), do: {:error, @invalid}

  defp add_clip({_, @max_turns}, _),
    do: {:halt, {:error, "Replay supports at most 512 Live voice turns."}}

  defp add_clip({{log, at, wav}, _}, acc) do
    first = acc.first || log
    body = decode(log.response_body)

    status =
      case body["audio_capture"] do
        nil -> nil
        %{} = capture -> capture["input"]
        _ -> :invalid
      end

    cond do
      first.router_id != log.router_id or first.end_user_id != log.end_user_id or
          "gemini_audio_unavailable" in (log.truncation_flags || []) ->
        {:halt, {:error, @invalid}}

      status == "saved" and is_integer(at) and at > 0 ->
        append_pcm(acc, log, at, wav)

      is_nil(status) and is_nil(wav) and (tool_continuation?(body) or close_record?(body)) ->
        {:cont, %{acc | first: first}}

      true ->
        {:halt, {:error, @invalid}}
    end
  end

  defp close_record?(
         %{"dodoEnded" => %{}, "usageMetadata" => %{"boundary" => "socket_close"}} = body
       ), do: accounting_only?(body)

  defp close_record?(
         %{"usageMetadata" => %{"boundary" => "socket_close", "cumulativeUsage" => usage}} = body
       )
       when is_map(usage), do: accounting_only?(body)

  defp close_record?(
         %{"bridge" => "gemini_live_to_gpt_live", "usage" => %{"boundary" => "socket_close"}} =
           body
       ),
       do: accounting_only?(body)

  defp close_record?(_), do: false

  defp accounting_only?(body),
    do:
      is_nil(body["transcript"]) and
        (body["timeline"] in [nil, []] or
           match?(
             [%{"type" => name}] when name in ["turn_completed", "session_closed"],
             body["timeline"]
           ))

  # A tool response can generate another completion without new microphone input.
  defp tool_continuation?(body) do
    events = List.wrap(body["timeline"])

    not match?(%{"input" => _}, body["transcript"]) and
      Enum.any?(events, &match?(%{"type" => "tool_response"}, &1)) and
      not Enum.any?(events, &match?(%{"type" => "input_transcript"}, &1))
  end

  defp append_pcm(acc, log, at, wav) do
    origin = acc.origin || at
    observed = at - origin
    offset = max(observed, acc.next)

    with {:ok, data} <- pcm(wav),
         true <- offset - observed <= 500,
         true <- acc.clips == [] or observed > hd(acc.clips).offset_ms,
         finish = offset + div(byte_size(data) + 31, 32),
         true <- finish <= @max_ms do
      clip = %{log_id: log.id, offset_ms: offset, recorded_offset_ms: observed, pcm: data}

      {:cont,
       %{
         acc
         | first: acc.first || log,
           origin: origin,
           next: finish,
           clips: [clip | acc.clips],
           max_shift: max(acc.max_shift, offset - observed)
       }}
    else
      _ ->
        {:halt,
         {:error,
          "Replay requires valid 16 kHz microphone clips within ten minutes, in order with at most 500 ms of timing adjustment."}}
    end
  end

  defp session_source({:error, _} = error), do: error
  defp session_source(%{clips: []}), do: {:error, @invalid}

  defp session_source(acc) do
    setup = decode(acc.first.request_body)["setup"]

    warnings =
      []
      |> warn(not is_map(setup), "This session has no recorded setup.")
      |> warn(
        acc.max_shift > 0,
        "Microphone clips shifted by up to #{acc.max_shift} ms to keep overlapping samples in order."
      )

    {:ok,
     %{
       log: acc.first,
       setup: if(is_map(setup), do: setup, else: %{}),
       warnings: warnings,
       pcm: Enum.reverse(acc.clips),
       history: [],
       tools: []
     }}
  end

  defp pcm(
         <<"RIFF", total::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
           16000::little-32, 32000::little-32, 2::little-16, 16::little-16, "data",
           size::little-32, data::binary-size(size)>>
       )
       when total == size + 36 and size in 2..2_097_152 and rem(size, 2) == 0, do: {:ok, data}

  defp pcm(_), do: :error

  defp history(query, source) do
    query =
      if is_nil(source.end_user_id),
        do: from(l in query, where: is_nil(l.end_user_id)),
        else: from(l in query, where: l.end_user_id == ^source.end_user_id)

    rows =
      Repo.all(
        from l in query,
          where: l.router_id == ^source.router_id and l.inserted_at < ^source.inserted_at,
          order_by: [desc: l.inserted_at, desc: l.id],
          limit: @history_limit + 1,
          select: {l.response_body, l.truncation_flags}
      )

    {history, _, gaps} =
      rows
      |> Enum.take(@history_limit)
      |> Enum.reduce_while({[], @history_bytes, false}, &prepend_turn/2)

    {history,
     warn(
       [],
       gaps or length(rows) > @history_limit,
       "Some prior transcripts or tool results are incomplete or missing."
     )}
  end

  defp prepend_turn({raw, flags}, {history, budget, gaps}) do
    body = decode(raw)
    transcript = if is_map(body["transcript"]), do: body["transcript"], else: %{}
    {pairs, incomplete} = tools(body)
    input = text("user", transcript["input"])
    output = text("model", transcript["output"])
    turns = input ++ Enum.flat_map(pairs, &exchange/1) ++ output
    left = budget - IO.iodata_length(Jason.encode_to_iodata!(turns))

    if left < 0 do
      {:halt, {history, 0, true}}
    else
      gap = input == [] or output == [] or incomplete or (flags || []) != []
      {:cont, {turns ++ history, left, gaps or gap}}
    end
  end

  defp text(role, text) when is_binary(text) and text != "",
    do: [%{"role" => role, "parts" => [%{"text" => text}]}]

  defp text(_, _), do: []

  defp exchange(pair) do
    [
      %{
        "role" => "model",
        "parts" => [%{"functionCall" => %{"name" => pair.name, "args" => pair.args}}]
      },
      %{
        "role" => "user",
        "parts" => [%{"functionResponse" => %{"name" => pair.name, "response" => pair.response}}]
      }
    ]
  end

  # Preserve call order even if parallel responses arrive in reverse order.
  defp tools(body) do
    events = List.wrap(body["timeline"])
    calls = for %{"type" => "tool_call"} = call <- events, do: call
    results = for %{"type" => "tool_response"} = result <- events, do: result

    pairs =
      for %{"id" => id, "name" => name} = call <- calls,
          is_binary(id) and id != "" and is_binary(name),
          args = Map.get(call, "args", %{}),
          is_map(args),
          Enum.count(calls, &(&1["id"] == id)) == 1,
          not Enum.any?(events, &match?(%{"type" => "tool_call_cancellation", "id" => ^id}, &1)),
          [%{"response" => response} = result] <- [Enum.filter(results, &(&1["id"] == id))],
          is_map(response) and Map.get(result, "name", name) == name,
          result["willContinue"] != true and result["will_continue"] != true,
          do: %{name: name, args: args, response: response}

    {pairs, length(pairs) != length(calls) or length(pairs) != length(results)}
  end

  defp decode(raw) do
    case Jason.decode(raw || "") do
      {:ok, map} when is_map(map) -> map
      _ -> %{}
    end
  end

  defp warn(warnings, true, message), do: [message | warnings]
  defp warn(warnings, false, _), do: warnings
end
