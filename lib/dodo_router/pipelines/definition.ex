defmodule DodoRouter.Pipelines.Definition do
  @moduledoc "Validate an immutable pipeline recipe and expand its variation matrix."
  @base ~w(name input concurrency max_cost_usd)
  @target ~w(provider_key_id model)
  @text @target ++
          ~w(history max_tokens system_prompt reasoning_effort usd_per_million_input_tokens usd_per_million_output_tokens)
  @speech @target ++
            ~w(max_characters seconds interrupt_after_ms voice voices voice_settings usd_per_1000_characters)
  @rates ~w(usd_per_million_input_tokens usd_per_million_output_tokens usd_per_1000_characters)

  def compile(d) do
    check(
      is_map(d) and byte_size(Jason.encode!(d)) <= 131_072,
      "Supply a definition up to 128 KiB."
    )

    check(
      text?(d["name"], 120) and text?(d["input"], 16384),
      "Supply a name and input up to 16 KiB."
    )

    limit = d["max_cost_usd"]

    check(
      is_number(limit) and limit > 0 and limit <= 1000,
      "Set max_cost_usd above zero and at most 1000."
    )

    concurrency = Map.get(d, "concurrency", 2)
    check(concurrency in 1..4, "Choose concurrency from 1 to 4.")
    candidates = expand(d)
    for c <- candidates, stage <- c.stages, do: validate(stage)

    {:ok,
     %{
       name: d["name"],
       input: d["input"],
       budget: limit,
       concurrency: concurrency,
       candidates: candidates
     }}
  catch
    {:invalid, reason} -> {:error, reason}
  end

  defp expand(%{"template" => "storytelling"} = d) do
    allowed(d, @base ++ ~w(template writers speech seconds))
    speech = d["speech"]
    allowed(speech, @speech)
    voices = speech["voices"]
    check(is_map(voices) and map_size(voices) in 1..8, "Choose one to eight character voices.")

    check(
      Enum.any?(Map.values(voices), &(&1 != speech["voice"])),
      "Choose a cast voice different from the narrator."
    )

    check(array?(d["writers"], 6), "Choose one to six writers.")
    characters = voices |> Map.keys() |> Enum.sort() |> Enum.join(", ")

    format =
      "Write a spoken story as plain dialogue lines. Start every line with a speaker name and colon. Use narrator for narration and these characters for dialogue: #{characters}. Include narration and character dialogue. No markdown."

    for writer <- d["writers"], mode <- ["Single narrator", "Cast"] do
      allowed(writer, @text)

      check(
        text?(writer["model"], 200) and is_binary(Map.get(writer, "system_prompt", "")),
        "Specify a writer model and text instructions."
      )

      prompt = String.trim(Map.get(writer, "system_prompt", "") <> "\n" <> format)

      write =
        Map.merge(Map.put_new(writer, "max_tokens", 4096), %{
          "type" => "text",
          "id" => "write",
          "system_prompt" => prompt
        })

      speak =
        Map.merge(speech, %{
          "type" => "speech",
          "id" => "narrate",
          "voices" => if(mode == "Cast", do: voices, else: %{}),
          "seconds" => Map.get(d, "seconds", Map.get(speech, "seconds", 30))
        })

      %{name: writer["model"] <> " · " <> mode, stages: [write, speak]}
    end
  end

  defp expand(d) do
    allowed(d, @base ++ ~w(stages variations))
    stages = d["stages"]
    variations = Map.get(d, "variations", [%{"name" => "Baseline", "overrides" => %{}}])
    check(array?(stages, 6) and array?(variations, 12), "Use 1–6 stages and 1–12 variations.")
    for stage <- stages, do: validate(stage)
    ids = Enum.map(stages, & &1["id"])
    check(Enum.uniq(ids) == ids, "Use unique stage IDs.")

    check(
      Enum.all?(Enum.drop(stages, -1), &(&1["type"] == "text")),
      "Only the final stage may produce speech."
    )

    for v <- variations do
      allowed(v, ~w(name overrides))
      check(text?(v["name"], 120), "Name each variation.")
      overrides = v["overrides"]
      allowed(overrides, ids)

      changed =
        for stage <- stages do
          patch = Map.get(overrides, stage["id"], %{})
          allowed(patch, fields(stage["type"]))
          Map.merge(stage, patch)
        end

      %{name: v["name"], stages: changed}
    end
  end

  defp fields("text"), do: @text
  defp fields("speech"), do: @speech
  defp fields(_), do: throw({:invalid, "Choose a text or speech stage."})

  defp validate(stage) do
    check(is_map(stage) and identifier?(stage["id"]), "Specify a valid stage ID.")
    allowed(stage, ~w(id type) ++ fields(stage["type"]))
    key = stage["provider_key_id"]

    check(
      text?(stage["model"], 200) and is_binary(key) and byte_size(key) == 36 and
        match?({:ok, _}, Ecto.UUID.cast(key)),
      "Choose a model and connection for each stage."
    )

    for rate <- @rates, Map.has_key?(stage, rate) do
      check(
        is_number(stage[rate]) and stage[rate] > 0 and stage[rate] <= 1_000_000,
        "Use positive unit prices up to 1000000."
      )
    end

    case stage["type"] do
      "text" ->
        prompt = Map.get(stage, "system_prompt", "")
        history = Map.get(stage, "history", [])

        check(
          is_list(history) and
            Enum.all?(history, fn
              %{"role" => role, "content" => body} = msg ->
                map_size(msg) == 2 and role in ["assistant", "user"] and is_binary(body)

              _ ->
                false
            end),
          "History must contain text user and assistant messages."
        )

        check(
          is_binary(prompt) and byte_size(prompt) <= 16384 and
            Map.get(stage, "max_tokens", 800) in 1..4096,
          "Check the instruction and token limit."
        )

        check(
          is_nil(stage["reasoning_effort"]) or
            stage["reasoning_effort"] in ~w(none minimal low medium high xhigh),
          "Unsupported reasoning effort."
        )

      "speech" ->
        voices = Map.get(stage, "voices", %{})

        check(
          Map.get(stage, "interrupt_after_ms", 0) in 0..60000,
          "Choose a simulated interruption between 0 and 60000 ms."
        )

        check(
          Map.get(stage, "seconds", 30) in 1..60 and
            Map.get(stage, "max_characters", 1200) in 1..5000,
          "Use 1–60 seconds and up to 5000 characters."
        )

        check(
          voice?(stage["voice"]) and is_map(voices) and map_size(voices) <= 8 and
            Enum.all?(voices, fn {k, v} ->
              identifier?(k) and String.downcase(k) != "narrator" and voice?(v)
            end),
          "Supply a narrator voice and valid character voice IDs."
        )

        check(
          length(Enum.uniq_by(Map.keys(voices), &String.downcase/1)) == map_size(voices),
          "Character names must be distinct regardless of case."
        )

        settings = Map.get(stage, "voice_settings", %{})
        allowed(settings, ~w(speed stability similarity_boost style use_speaker_boost))

        check(
          Enum.all?(settings, fn
            {"use_speaker_boost", b} -> is_boolean(b)
            {"speed", v} -> is_number(v) and v >= 0.7 and v <= 1.2
            {_, v} -> is_number(v) and v >= 0 and v <= 1
          end),
          "Invalid voice settings."
        )
    end
  end

  defp allowed(map, keys),
    do:
      check(
        is_map(map) and Map.keys(map) -- keys == [],
        "Unexpected fields or missing configuration."
      )

  defp identifier?(s), do: is_binary(s) and Regex.match?(~r/\A[a-zA-Z][a-zA-Z0-9_-]{0,39}\z/, s)
  defp voice?(s), do: is_binary(s) and Regex.match?(~r/\A[a-zA-Z0-9_-]{1,128}\z/, s)
  defp text?(s, max), do: is_binary(s) and byte_size(s) <= max and String.trim(s) != ""
  defp array?(s, max), do: is_list(s) and length(s) in 1..max
  defp check(true, _), do: :ok
  defp check(false, msg), do: throw({:invalid, msg})
end
