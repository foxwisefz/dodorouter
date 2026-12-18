defmodule DodoRouter.Pipelines.Sources do
  @moduledoc "Find reusable production prompts and trace-linked speech without rerouting either."
  import Ecto.Query
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Pipelines.Definition
  alias DodoRouter.Providers.ProviderKey
  alias DodoRouter.Routers.Router
  alias DodoRouter.Traces.Headers
  alias DodoRouter.Repo

  @missing "Choose an accessible production request with a complete text prompt and its original connection."

  def discover(scope, router_ids, filters), do: discover(scope, router_ids, filters, %{})

  def discover(scope, router_ids, filters, saved_clips),
    do: discover(scope, router_ids, filters, saved_clips, &suggestions/3)

  @doc false
  def discover_paths(scope, router_ids, filters),
    do: discover(scope, router_ids, filters, %{}, &linked/3)

  defp discover(scope, router_ids, filters, saved_clips, speech) do
    limit = Map.get(filters, "limit", 20)

    if limit in 1..50 and valid_filters?(filters) do
      logs = authorized(scope, router_ids)

      writers =
        logs
        |> writers()
        |> filtered(filters)
        |> pages(250, filters["step_id"])
        |> Stream.map(&writer/1)
        |> Stream.reject(&is_nil/1)
        |> Enum.take(limit)

      sessions =
        writers |> Enum.map(& &1.log.session_id) |> Enum.reject(&(&1 in [nil, ""])) |> Enum.uniq()

      # Fetch the exact saved speech requests independently of the recent window.
      pinned_ids = saved_clips |> Map.values() |> Enum.filter(&uuid?/1)

      pinned =
        logs
        |> speech()
        |> where([l], l.id in ^pinned_ids and l.session_id in ^sessions)
        |> details()
        |> Repo.all()

      clips =
        logs
        |> speech()
        |> where([l], l.session_id in ^sessions)
        |> pages(500, nil)
        |> Stream.concat(pinned)
        |> Stream.uniq_by(& &1.id)
        |> Stream.map(&clip/1)
        |> Stream.reject(&is_nil/1)
        |> Enum.group_by(& &1.log.session_id)

      rows =
        for w <- writers do
          saved = saved_clips[w.log.id]
          row = summary(w, speech.(w.log, Map.get(clips, w.log.session_id, []), saved))
          if is_nil(saved) or Enum.any?(row["speech"], &(&1["id"] == saved)), do: row
        end

      {:ok, Enum.reject(rows, &is_nil/1)}
    else
      {:error, "Use valid source IDs, text filters and a limit of 1–50."}
    end
  rescue
    DBConnection.ConnectionError ->
      {:error,
       "Traffic search timed out or lost its connection. Try again with a specific router or session."}
  end

  @doc "Distinct recent ElevenLabs configurations eligible for an explicit listening test."
  def voices(scope, ids) do
    authorized(scope, ids)
    |> speech()
    |> pages(250, nil)
    |> Stream.map(&clip/1)
    |> Stream.reject(&is_nil/1)
    |> Stream.uniq_by(&{&1.log.router_id, &1.stage})
    |> Stream.map(&voice_summary/1)
    |> Enum.take(20)
  rescue
    DBConnection.ConnectionError -> []
  end

  def voice(scope, ids, id) do
    case voice_reference(scope, ids, id) do
      {:ok, reference} -> reference.summary
      _ -> nil
    end
  end

  @doc false
  def voice_reference(scope, ids, id) do
    with true <- uuid?(id),
         %{log: log, stage: stage, warnings: warnings} = clip <-
           authorized(scope, ids)
           |> speech()
           |> where([l], l.id == ^id)
           |> details()
           |> Repo.one()
           |> clip() do
      {:ok,
       %{summary: voice_summary(clip), router_id: log.router_id, stage: stage, warnings: warnings}}
    else
      _ -> {:error, "Select an accessible test voice with its original ElevenLabs connection."}
    end
  end

  defp voice_summary(%{log: log, stage: stage}) do
    %{
      "id" => log.id,
      "router" => log.router,
      "model" => log.model,
      "voice" => stage["voice"],
      "connection" => log.key_label
    }
  end

  def load(scope, router_ids, writer_id, speech_id) do
    logs = authorized(scope, router_ids)

    with true <- uuid?(writer_id),
         %{log: log} = w <-
           logs
           |> writers()
           |> details()
           |> where([l], l.id == ^writer_id)
           |> Repo.one()
           |> writer(),
         {:ok, clip, relationship} <- selected(logs, log, speech_id) do
      speech = clip && clip.stage
      warnings = w.warnings ++ if(clip, do: clip.warnings, else: [])

      warnings =
        if relationship == "same_session",
          do: [
            "Speech shares this session but has no direct link to this writer. Confirm the voice before running."
            | warnings
          ],
          else: warnings

      source = %{
        "writer_log_id" => log.id,
        "speech_log_id" => speech_id,
        "router_ids" =>
          Enum.uniq([log.router_id] ++ if(clip, do: [clip.log.router_id], else: [])),
        "session_id" => log.session_id,
        "step_id" => log.step_id,
        "relationship" => relationship,
        "warnings" => warnings
      }

      {:ok,
       %{
         router_id: log.router_id,
         input: w.input,
         writer: w.stage,
         speech: speech,
         source: source
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, @missing}
    end
  end

  defp selected(_, _, nil), do: {:ok, nil, nil}

  defp selected(logs, log, id) do
    with true <- uuid?(id) and log.session_id not in [nil, ""],
         %{log: audio} = clip <-
           logs
           |> speech()
           |> where([l], l.id == ^id and l.session_id == ^log.session_id)
           |> details()
           |> Repo.one()
           |> clip() do
      {:ok, clip, relationship(log, audio)}
    else
      _ ->
        {:error,
         "Choose an accessible ElevenLabs request from this session with its original connection."}
    end
  end

  defp valid_filters?(f) do
    Enum.all?(~w(router_id recording_id step_id), &(is_nil(f[&1]) or uuid?(f[&1]))) and
      Enum.all?(
        ~w(session_id model),
        &(is_nil(f[&1]) or (is_binary(f[&1]) and String.trim(f[&1]) != ""))
      ) and
      (is_nil(f["log_ids"]) or
         (is_list(f["log_ids"]) and length(f["log_ids"]) <= 50 and
            Enum.all?(f["log_ids"], &uuid?/1)))
  end

  defp uuid?(id),
    do: is_binary(id) and byte_size(id) == 36 and match?({:ok, _}, Ecto.UUID.cast(id))

  defp filtered(query, filters) do
    Enum.reduce(filters, query, fn
      {_, nil}, q -> q
      {"log_ids", ids}, q -> where(q, [l], l.id in ^ids)
      {"session_id", id}, q -> where(q, [l], l.session_id == ^id)
      {"router_id", id}, q -> where(q, [l], l.router_id == ^id)
      {"recording_id", id}, q -> where(q, [l], l.recording_id == ^id)
      {"model", model}, q -> where(q, [l], l.final_model == ^model)
      _, q -> q
    end)
  end

  defp authorized(scope, router_ids) do
    from l in RequestLog,
      join: r in Router,
      on: r.id == l.router_id,
      where:
        r.user_id == ^scope.user.id and l.router_id in ^router_ids and l.traffic_type == "proxy" and
          l.status in ["success", "fallback"] and is_nil(l.replayed_from_id) and
          is_nil(l.idempotent_replay_of_id) and not is_nil(l.request_body),
      order_by: [desc: l.inserted_at, desc: l.id]
  end

  # Only inspect large JSON payloads after the database has returned a bounded
  # list of IDs. A LIMIT on the joined query still parses attempts across history.
  defp details(query) do
    from [l, r] in query,
      join: k in ProviderKey,
      on:
        k.user_id == r.user_id and
          fragment("?::text = ?->-1->>'provider_key_id'", k.id, l.attempted_steps),
      where:
        fragment("?->-1->>'status' = 'success'", l.attempted_steps) and
          fragment("octet_length(?) <= 262144", l.request_body) and
          ((l.call_type == "speech" and k.provider_slug == "elevenlabs") or
             (l.call_type == "completion" and k.provider_slug != "elevenlabs")),
      select: %{
        id: l.id,
        request_id: l.request_id,
        session_id: l.session_id,
        router_id: r.id,
        router: r.slug,
        inserted_at: l.inserted_at,
        model: l.final_model,
        provider: l.final_provider,
        key_id: k.id,
        key_slug: k.provider_slug,
        key_label: k.label,
        headers: l.request_headers,
        body: l.request_body,
        step_id: fragment("?->-1->>'step_id'", l.attempted_steps),
        effort: fragment("?->-1->>'reasoning_effort'", l.attempted_steps),
        tokens: fragment("?->-1->'max_tokens'", l.attempted_steps),
        temperature: fragment("?->-1->'temperature'", l.attempted_steps),
        thinking: fragment("?->-1->'thinking_enabled'", l.attempted_steps)
      }
  end

  defp writers(q), do: where(q, [l], l.call_type == "completion")

  defp speech(q), do: where(q, [l], l.call_type == "speech" and l.final_provider == "elevenlabs")

  defp pages(query, count, step_id) do
    details = details(query)

    details =
      if step_id,
        do: where(details, [l], fragment("?->-1->>'step_id'", l.attempted_steps) == ^step_id),
        else: details

    query
    |> select([l], l.id)
    |> limit(^count)
    |> Repo.all()
    |> Stream.chunk_every(50)
    |> Stream.flat_map(fn ids -> Repo.all(where(details, [l], l.id in ^ids)) end)
  end

  # Compare the whole discovery window before truncating suggestions for the picker.
  # A cast or a change of voice settings cannot be replayed as a single narrator.
  defp linked(writer, clips, _saved) do
    clips
    |> Enum.filter(&(relationship(writer, &1.log) in ~w(parent_span parent_request)))
    |> Enum.uniq_by(&{&1.log.router_id, &1.stage})
    |> case do
      [clip] ->
        %{
          "id" => clip.log.id,
          "router_id" => clip.log.router_id,
          "model" => clip.log.model,
          "voice" => clip.stage["voice"],
          "connection" => clip.log.key_label,
          "fingerprint" =>
            :crypto.hash(:sha256, :erlang.term_to_binary(clip.stage, [:deterministic]))
        }

      _ ->
        nil
    end
  end

  defp suggestions(l, clips, saved) do
    suggestions =
      for c <- clips do
        %{
          "id" => c.log.id,
          "router_id" => c.log.router_id,
          "model" => c.log.model,
          "voice" => c.stage["voice"],
          "relationship" => relationship(l, c.log)
        }
      end

    ranks = %{"parent_span" => 0, "parent_request" => 1, "same_session" => 2}

    suggestions
    |> Enum.sort_by(&{&1["id"] != saved, ranks[&1["relationship"]]})
    |> Enum.take(10)
  end

  defp summary(w, speech) do
    l = w.log

    %{
      "id" => l.id,
      "router_id" => l.router_id,
      "router" => l.router,
      "session_id" => l.session_id,
      "model" => l.model,
      "provider_key_id" => l.key_id,
      "step_id" => l.step_id,
      "reasoning_effort" => w.stage["reasoning_effort"],
      "inserted_at" => DateTime.to_iso8601(l.inserted_at),
      "preview" => String.slice(w.input, 0, 160),
      "speech" => speech
    }
  end

  defp relationship(writer, audio) do
    links = audio.headers
    parents = [links["x-dodo-parent-span-id"], links["x-dodo-cause-id"]] |> Enum.reject(&is_nil/1)

    cond do
      writer.headers["x-dodo-span-id"] in parents -> "parent_span"
      writer.request_id in parents -> "parent_request"
      true -> "same_session"
    end
  end

  defp clip(nil), do: nil

  defp clip(l) do
    with {:ok, body} when is_map(body) <- Jason.decode(l.body),
         stage = Map.merge(target(l, "speak", "speech"), Map.take(body, ~w(voice voice_settings))),
         true <- valid?("sample", stage) do
      extras = Map.drop(body, ~w(voice voice_settings input model output_format response_format))

      warnings =
        if map_size(extras) > 0,
          do: ["Additional speech options are omitted in Studio."],
          else: []

      %{log: minimal(l), stage: stage, warnings: warnings}
    else
      _ -> nil
    end
  end

  defp target(l, id, type),
    do: %{"id" => id, "type" => type, "provider_key_id" => l.key_id, "model" => l.model}

  defp minimal(l),
    do: l |> Map.delete(:body) |> Map.put(:headers, Headers.read(l.headers))

  defp writer(nil), do: nil

  defp writer(l) do
    with true <- ProviderKey.adapter_provider(l.key_slug) == l.provider,
         {:ok, %{"messages" => [_ | _] = messages} = body} <- Jason.decode(l.body),
         true <- body["tools"] in [nil, []] and is_nil(body["functions"]),
         {:ok, system, history, input} <- turns(messages, body["system"]),
         tokens when is_integer(tokens) <-
           body["max_completion_tokens"] || body["max_tokens"] || l.tokens || 800,
         stage =
           target(l, "write", "text")
           |> Map.put("max_tokens", min(tokens, 4096))
           |> put("system_prompt", system)
           |> put("history", history)
           |> put("reasoning_effort", body["reasoning_effort"] || l.effort),
         true <- valid?(input, stage) do
      extra =
        Map.drop(
          body,
          ~w(messages model system tools stream stream_options metadata user store max_completion_tokens max_tokens reasoning_effort _truncation_flags)
        )

      warnings =
        for {true, msg} <- [
              {not is_nil(body["reasoning_effort"]),
               "The client supplied reasoning effort. Update the client if it overrides the new routing default."},
              {tokens > 4096, "Studio caps the writer at 4,096 tokens."},
              {map_size(extra) > 0 or not is_nil(l.temperature) or not is_nil(l.thinking),
               "Additional generation settings are omitted in Studio."}
            ],
            do: msg

      %{log: minimal(l), stage: stage, input: input, warnings: warnings}
    else
      _ -> nil
    end
  end

  defp put(map, _, v) when v in [nil, []], do: map
  defp put(map, key, v), do: Map.put(map, key, v)

  defp valid?(input, stage),
    do:
      match?(
        {:ok, _},
        Definition.compile(%{
          "name" => "Imported",
          "input" => input,
          "max_cost_usd" => 1,
          "stages" => [stage]
        })
      )

  defp turns(messages, system) do
    all =
      if is_nil(system),
        do: messages,
        else: [%{"role" => "system", "content" => system} | messages]

    parsed =
      Enum.map(all, fn
        %{"role" => role, "content" => value} = message when role in ~w(system user assistant) ->
          if not (Map.has_key?(message, "tool_calls") or Map.has_key?(message, "function_call")),
            do: %{"role" => role, "content" => content(value)}

        _ ->
          nil
      end)

    if Enum.all?(parsed, &(&1 && is_binary(&1["content"]))) do
      {instructions, dialogue} = Enum.split_while(parsed, &(&1["role"] == "system"))

      case List.pop_at(dialogue, -1) do
        {%{"role" => "user", "content" => input}, history} ->
          if Enum.all?(history, &(&1["role"] in ~w(user assistant))),
            do: {:ok, Enum.map_join(instructions, "\n\n", & &1["content"]), history, input}

        _ ->
          nil
      end
    end
  end

  defp content(text) when is_binary(text) do
    unless String.ends_with?(text, "... [truncated]"), do: text
  end

  defp content([_ | _] = blocks) do
    parts =
      Enum.map(blocks, fn
        %{"type" => "text", "text" => text} when is_binary(text) -> content(text)
        _ -> nil
      end)

    if Enum.all?(parts, &is_binary/1), do: Enum.join(parts, "\n")
  end

  defp content(_), do: nil
end
