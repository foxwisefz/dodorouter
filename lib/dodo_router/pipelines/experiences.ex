defmodule DodoRouter.Pipelines.Experiences do
  @moduledoc "Discover comparable writer and narration paths and propose isolated trials."
  import Ecto.Query
  alias DodoRouter.{Models, Pipelines.Sources, Providers.ProviderKey, Repo, Routers.Router}

  @writer ~w(router_id step_id provider_key_id model reasoning_effort)
  @speech ~w(router_id model voice connection)
  @efforts ~w(none minimal low medium high xhigh)
  @goals %{
    "speed" => "Which response feels faster without sacrificing quality?",
    "cost" => "Can we lower cost while keeping the quality of the experience?",
    "model" => "Which response would you ship?"
  }

  def discover(scope, ids, filters) do
    with {:ok, rows} <- Sources.discover_paths(scope, ids, Map.put_new(filters, "limit", 50)) do
      slugs =
        Repo.all(
          from r in Router,
            where: r.user_id == ^scope.user.id and r.id in ^ids,
            select: {r.id, r.slug}
        )
        |> Map.new()

      catalogs = catalogs(scope, rows)

      journeys =
        rows
        |> Enum.map(fn row ->
          clip = row["speech"]
          path = Map.take(row, @writer) |> Map.put("speech", clip && Map.delete(clip, "id"))

          sample = %{
            "writer_log_id" => row["id"],
            "session_id" => row["session_id"],
            "preview" => row["preview"]
          }

          sample = if clip, do: Map.put(sample, "speech_log_id", clip["id"]), else: sample
          {path, sample}
        end)
        |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
        |> Enum.map(fn {path, samples} ->
          cases =
            samples
            |> Enum.uniq_by(fn s ->
              if s["session_id"] in [nil, ""],
                do: {:log, s["writer_log_id"]},
                else: s["session_id"]
            end)
            |> Enum.take(20)

          speech = path["speech"]

          Map.merge(path, %{
            "id" =>
              :crypto.hash(:sha256, :erlang.term_to_binary(path, [:deterministic]))
              |> Base.encode16(case: :lower),
            "router" => slugs[path["router_id"]],
            "speech" =>
              speech && Map.put(Map.take(speech, @speech), "router", slugs[speech["router_id"]]),
            "cases" => cases,
            "suggestions" => suggestions(path, Map.get(catalogs, path["provider_key_id"], []))
          })
        end)
        |> Enum.sort_by(&{is_nil(&1["speech"]), -length(&1["cases"]), &1["id"]})

      {:ok, journeys}
    end
  end

  defp catalogs(scope, rows) do
    ids = Enum.uniq(Enum.map(rows, & &1["provider_key_id"]))

    keys =
      Repo.all(
        from k in ProviderKey,
          where:
            k.user_id == ^scope.user.id and k.id in ^ids and
              (is_nil(k.status) or k.status not in ["invalid", "quota_exceeded"]),
          select: {k.id, k.provider_slug}
      )

    catalogs =
      keys
      |> Enum.map(&elem(&1, 1))
      |> Enum.uniq()
      |> Map.new(fn slug ->
        {slug, Models.offerable_models(slug) |> Enum.filter(&writer?/1)}
      end)

    Map.new(keys, fn {id, slug} -> {id, catalogs[slug]} end)
  end

  defp writer?(m) do
    output = get_in(m.metadata, ["modalities", "output"])

    (is_nil(output) or (is_list(output) and "text" in output)) and
      not String.contains?(m.model_id, ["realtime", "live-", "embedding", "-tts"]) and
      Enum.all?(
        [m.input_price_per_million, m.output_price_per_million],
        &(is_struct(&1, Decimal) and Decimal.positive?(&1))
      )
  end

  defp suggestions(path, catalog) do
    current = Enum.find(catalog, &(&1.model_id == path["model"]))
    effort = path["reasoning_effort"]
    others = Enum.reject(catalog, &(&1 == current))

    lower =
      if current && effort in @efforts && effort in (current.reasoning_efforts || []) do
        @efforts
        |> Enum.take_while(&(&1 != effort))
        |> Enum.reverse()
        |> Enum.find(&(&1 in (current.reasoning_efforts || [])))
      end

    cheap =
      current &&
        Enum.find(others, fn m ->
          Decimal.lt?(m.output_price_per_million, current.output_price_per_million) and
            Decimal.lte?(m.input_price_per_million, current.input_price_per_million)
        end)

    # Prefer another member of the same model family where one is available.
    family = fn m ->
      m.model_id |> Path.basename() |> String.split(~r/[-_.0-9]/, parts: 2) |> hd()
    end

    alternative =
      current && (Enum.find(others, &(family.(&1) == family.(current))) || List.first(others))

    [
      lower && suggestion("speed", current, lower, "Try less reasoning on the same writer."),
      cheap &&
        suggestion(
          "cost",
          cheap,
          effort,
          "Lower output token rate with no increase in input rate."
        ),
      alternative &&
        suggestion("model", alternative, effort, "Compare another writer on the same connection.")
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp suggestion(goal, model, effort, reason) do
    %{
      "goal" => goal,
      "reason" => reason,
      "model" => model.model_id,
      "reasoning_effort" => if(effort in (model.reasoning_efforts || []), do: effort)
    }
  end

  def plan(journey, opts) do
    goal = Map.get(opts, "goal", "model")
    count = Map.get(opts, "count", 5)
    key = Map.get(opts, "provider_key_id", journey["provider_key_id"])
    suggestion = Enum.find(journey["suggestions"], &(&1["goal"] == goal))
    model = Map.get(opts, "model", suggestion && suggestion["model"])

    default_effort =
      if opts["model"],
        do: journey["reasoning_effort"],
        else: suggestion && suggestion["reasoning_effort"]

    effort = Map.get(opts, "reasoning_effort", default_effort)
    seconds = Map.get(opts, "seconds", 30)
    budget = Map.get(opts, "max_cost_usd", 5)
    voice = opts["voice_log_id"]

    cond do
      not Map.has_key?(@goals, goal) ->
        {:error, "Choose speed, cost or model."}

      not is_nil(voice) and not is_nil(journey["speech"]) ->
        {:error, "Use the linked narration for this comparison."}

      not is_nil(voice) and
          not (is_binary(voice) and byte_size(voice) == 36 and
                   match?({:ok, _}, Ecto.UUID.cast(voice))) ->
        {:error, "Choose a recorded ElevenLabs test voice."}

      count not in 1..20 ->
        {:error, "Choose between 1 and 20 cases."}

      seconds not in 1..60 ->
        {:error, "Choose between 1 and 60 seconds."}

      not (is_number(budget) and budget > 0 and budget <= 1000) ->
        {:error, "Choose a positive budget up to $1,000."}

      key != journey["provider_key_id"] and is_nil(opts["model"]) ->
        {:error, "Specify a model when changing connections."}

      not is_binary(model) or String.trim(model) == "" ->
        {:error, "No automatic suggestion for this goal. Choose a model to compare."}

      not is_nil(effort) and effort not in @efforts ->
        {:error, "Choose a supported reasoning effort."}

      model == journey["model"] and key == journey["provider_key_id"] and
          effort == journey["reasoning_effort"] ->
        {:error, "Choose a different model, connection or reasoning effort."}

      true ->
        candidate = %{
          "name" => "Challenger",
          "model" => model,
          "provider_key_id" => key,
          "reasoning_effort" => effort
        }

        cases =
          journey["cases"]
          |> Enum.take(count)
          |> Enum.map(&Map.take(&1, ~w(writer_log_id speech_log_id)))

        attrs = %{
          "name" =>
            if(journey["speech"] || voice, do: "Listening comparison", else: "Writing comparison"),
          "objective" => @goals[goal],
          "cases" => cases,
          "candidates" => [candidate],
          "max_cost_usd" => budget,
          "seconds" => seconds
        }

        {:ok, if(voice, do: Map.put(attrs, "voice_log_id", voice), else: attrs)}
    end
  end
end
