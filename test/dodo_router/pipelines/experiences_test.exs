defmodule DodoRouter.Pipelines.ExperiencesTest do
  use DodoRouter.DataCase, async: true

  import DodoRouter.AccountsFixtures
  import DodoRouter.RoutersFixtures
  import DodoRouter.ProvidersFixtures

  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Models.Model}
  alias DodoRouter.Pipelines.{Experiences, Sources, Trials}

  setup do
    user = user_fixture()
    {router, _} = router_fixture(user)
    {audio, _} = router_fixture(user)
    writer = provider_key_fixture(user, %{provider_slug: "openai"})
    voice = provider_key_fixture(user, %{provider_slug: "elevenlabs"})

    for {name, input, output} <- [{"paper-v1", 2, 4}, {"paper-v2", 1, 2}, {"paper-v3", 0, 8}] do
      Repo.insert!(%Model{
        provider_slug: "openai",
        model_id: name,
        display_name: name,
        input_price_per_million: Decimal.new(input),
        output_price_per_million: Decimal.new(output),
        reasoning_efforts: ~w(low high)
      })
    end

    %{
      scope: Scope.for_user(user),
      ids: [router.id, audio.id],
      writer: writer,
      voice: voice,
      step: Ecto.UUID.generate()
    }
  end

  defp log(c, session, span, voice \\ nil) do
    {router, key, type, model, body, header} =
      if voice do
        {List.last(c.ids), c.voice, "speech", "eleven_flash_v2_5", %{input: "Once", voice: voice},
         "x-dodo-parent-span-id"}
      else
        {hd(c.ids), c.writer, "completion", "paper-v1",
         %{messages: [%{role: "user", content: "Tell me a story"}]}, "x-dodo-span-id"}
      end

    Repo.insert!(%RequestLog{
      router_id: router,
      request_id: Ecto.UUID.generate(),
      inserted_at: DateTime.utc_now(),
      session_id: session,
      status: "success",
      final_provider: key.provider_slug,
      final_model: model,
      call_type: type,
      request_headers: Jason.encode!([[header, span]]),
      request_body: Jason.encode!(body),
      attempted_steps: [
        %{
          "status" => "success",
          "provider_key_id" => key.id,
          "step_id" => c.step,
          "reasoning_effort" => "high"
        }
      ]
    })
  end

  test "deduplicates sessions, never infers narration from proximity, and estimates a paired comparison",
       c do
    for {session, span} <- [{"story", "one"}, {"story", "two"}, {"other", "three"}] do
      log(c, session, span)
      log(c, session, span, "Max")
    end

    log(c, "ambiguous", "s")
    log(c, "ambiguous", "elsewhere", "Max")
    log(c, "cast", "cast")
    log(c, "cast", "cast", "Max")
    log(c, "cast", "cast", "Leo")
    assert {:ok, [audio, text] = journeys} = Experiences.discover(c.scope, c.ids, %{})
    assert {:ok, ^journeys} = Experiences.discover(c.scope, c.ids, %{})
    assert audio["speech"]["voice"] == "Max"
    assert audio["speech"]["connection"] == c.voice.label
    assert Enum.sort(Enum.map(audio["cases"], & &1["session_id"])) == ["other", "story"]
    assert is_nil(text["speech"])
    assert Enum.all?(text["cases"], &is_nil(&1["speech_log_id"]))
    assert {:ok, [%{"speech" => nil}]} = Experiences.discover(c.scope, [hd(c.ids)], %{})
    assert {:ok, []} = Experiences.discover(Scope.for_user(user_fixture()), c.ids, %{})
    assert {:ok, plan} = Experiences.plan(audio, %{"goal" => "speed"})
    assert [candidate] = plan["candidates"]
    assert candidate["provider_key_id"] == c.writer.id
    assert candidate["model"] == "paper-v1"
    assert candidate["reasoning_effort"] == "low"
    assert {:ok, %{cases: 2, candidates: 4}} = Trials.submit(c.scope, c.ids, plan, "estimate")
    assert {:ok, cheap} = Experiences.plan(audio, %{"goal" => "cost", "count" => 1})
    assert length(cheap["cases"]) == 1
    assert hd(cheap["candidates"])["model"] == "paper-v2"
  end

  test "checks every linked clip, including settings beyond the first ten and changes of credential",
       c do
    log(c, "mixed", "span")
    speech = log(c, "mixed", "span", "Max")

    speech
    |> Ecto.Changeset.change(
      request_body: Jason.encode!(%{input: "Once", voice: "Max", voice_settings: %{speed: 0.9}})
    )
    |> Repo.update!()

    for _ <- 1..10, do: log(c, "mixed", "span", "Max")

    log(c, "first", "a")
    log(c, "first", "a", "Max")
    log(c, "second", "b")
    other = provider_key_fixture(c.scope.user, %{provider_slug: "elevenlabs", label: "Second"})
    log(%{c | voice: other}, "second", "b", "Max")
    assert {:ok, [a, b, text]} = Experiences.discover(c.scope, c.ids, %{})
    assert a["id"] != b["id"]
    assert is_nil(text["speech"])
    assert [%{"session_id" => "mixed"}] = text["cases"]
    refute Jason.encode!([a, b, text]) =~ other.id
  end

  test "explicit experimental voice can cross sessions without inferring a production link", c do
    first = log(c, nil, "story")
    log(c, nil, "story-2")
    speech = log(c, "other", "other", "Max")
    assert [voice] = Sources.voices(c.scope, c.ids)
    assert voice == Sources.voice(c.scope, c.ids, speech.id)
    assert voice["connection"] == c.voice.label
    assert voice["voice"] == "Max"
    assert Enum.sort(Map.keys(voice)) == ~w(connection id model router voice)
    assert Sources.voices(c.scope, [hd(c.ids)]) == []
    assert is_nil(Sources.voice(Scope.for_user(user_fixture()), c.ids, speech.id))
    assert {:error, _} = Sources.load(c.scope, c.ids, first.id, speech.id)
    assert {:ok, [j]} = Experiences.discover(c.scope, c.ids, %{})

    assert {:error, _} =
             Experiences.plan(Map.put(j, "speech", %{}), %{
               "model" => "paper-v2",
               "voice_log_id" => speech.id
             })

    assert {:ok, d} = Experiences.plan(j, %{"model" => "paper-v2", "voice_log_id" => speech.id})
    assert d["voice_log_id"] == speech.id
    assert Enum.all?(d["cases"], &(not Map.has_key?(&1, "speech_log_id")))

    assert {:ok, %{voice: ^voice, cases: 2, warnings: warnings}} =
             Trials.submit(c.scope, c.ids, d, "estimate")

    assert Enum.any?(warnings, &String.contains?(&1, "test voice"))
    assert {:error, _} = Trials.submit(c.scope, [hd(c.ids)], d, "save")
    conflict = Map.put(hd(d["cases"]), "speech_log_id", speech.id)
    assert {:error, _} = Trials.submit(c.scope, c.ids, %{d | "cases" => [conflict]}, "save")
    assert {:ok, %{id: id}} = Trials.submit(c.scope, c.ids, d, "save")
    assert {:ok, %{"sources" => sources}} = DodoRouter.Pipelines.get(c.scope, c.ids, id, true)

    assert Enum.all?(
             sources,
             &(&1["relationship"] == "experiment_voice" and
                 &1["speech"]["provider_key_id"] == c.voice.id)
           )

    assert {:error, _} = DodoRouter.Pipelines.get(c.scope, [hd(c.ids)], id, true)
    Repo.delete!(speech)
    assert {:error, _} = Trials.submit(c.scope, c.ids, %{"experiment_id" => id}, "estimate")
  end

  test "a known bad key gets no suggestions and is never replaced by another key", c do
    log(c, "story", "one")
    c.writer |> Ecto.Changeset.change(status: "invalid") |> Repo.update!()
    other = provider_key_fixture(c.scope.user, %{provider_slug: "openai", label: "Backup"})
    assert {:ok, [journey]} = Experiences.discover(c.scope, c.ids, %{})
    assert journey["provider_key_id"] == c.writer.id
    assert journey["suggestions"] == []
    assert {:error, _} = Experiences.plan(journey, %{"goal" => "model"})

    assert {:ok, attrs} =
             Experiences.plan(journey, %{"model" => "paper-v2", "provider_key_id" => other.id})

    assert hd(attrs["candidates"])["provider_key_id"] == other.id
  end

  test "requires explicit overrides when no suggestion is available", c do
    log(c, "story", "one")
    assert {:ok, [journey]} = Experiences.discover(c.scope, c.ids, %{})
    j = Map.put(journey, "suggestions", [])
    assert {:error, _} = Experiences.plan(j, %{"goal" => "cost"})

    assert {:error, _} =
             Experiences.plan(j, %{"goal" => "speed", "provider_key_id" => Ecto.UUID.generate()})

    assert {:error, _} = Experiences.plan(j, %{"model" => "paper-v1"})
    assert {:error, _} = Experiences.plan(j, %{"model" => "paper-v2", "count" => 0})
    assert {:ok, d} = Experiences.plan(j, %{"model" => "paper-v2", "reasoning_effort" => nil})
    assert [%{"model" => "paper-v2", "reasoning_effort" => nil}] = d["candidates"]
    assert d["seconds"] == 30
    assert d["max_cost_usd"] == 5
  end

  test "suggestions preserve effort, rank by goal and explain the evidence", c do
    log(c, "story", "span")

    for {id, output, efforts} <- [
          {"aaa", "0.01", ~w(low)},
          {"paper-v4", "3.9", ~w(low high)},
          {"other", "0.5", ~w(high)},
          {"paper-v5", "3.9", ~w(high)}
        ] do
      Repo.insert!(%Model{
        provider_slug: "openai",
        model_id: id,
        display_name: id,
        input_price_per_million: Decimal.new(1),
        output_price_per_million: Decimal.new(output),
        reasoning_efforts: efforts
      })
    end

    {:ok, [path]} = Experiences.discover(c.scope, c.ids, %{})
    by_goal = Map.new(path["suggestions"], &{&1["goal"], &1})
    assert by_goal["cost"]["model"] == "other"
    assert by_goal["cost"]["reason"] =~ "$0.5"
    assert by_goal["speed"]["reason"] =~ "high"
    assert by_goal["model"]["model"] == "paper-v4"
    assert by_goal["quality"]["model"] == "paper-v4"
    assert by_goal["quality"]["reasoning_effort"] == "high"
    assert {:ok, quality} = Experiences.plan(path, %{"goal" => "quality"})
    assert quality["objective"] =~ "accuracy"

    assert {:error, reason} =
             Experiences.plan(path, %{"model" => "aaa", "reasoning_effort" => "high"})

    assert reason =~ "low"
    assert {:ok, _} = Experiences.plan(path, %{"model" => "aaa", "reasoning_effort" => nil})
  end
end
