defmodule DodoRouter.Traces.VoiceSource do
  @moduledoc "Build one replay input from a recorded Gemini Live turn and strictly earlier turns."
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Logs.VoiceClip, Repo, Routers.Router}

  @history_limit 100
  @history_bytes 512 * 1024

  def load(%Scope{user: user} = scope, session_id, log_id, allowed)
      when is_binary(session_id) and session_id != "" and is_list(allowed) do
    originals =
      from l in RequestLog,
        join: r in Router,
        on: r.id == l.router_id,
        where:
          r.user_id == ^user.id and l.router_id in ^allowed and l.session_id == ^session_id and
            l.call_type == "realtime" and l.final_provider == "google" and
            is_nil(l.replayed_from_id) and l.traffic_type == "proxy"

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
