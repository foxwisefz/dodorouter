defmodule DodoRouter.Pipelines.DefinitionTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Pipelines.Definition

  test "one story prompt produces all six combinations with one identical writing instruction" do
    writers =
      for model <- ~w(kimi-k3 kimi-k3.1-pro gemini-4-carbon),
          do: %{"model" => model, "provider_key_id" => Ecto.UUID.generate()}

    definition = %{
      "template" => "storytelling",
      "name" => "Bedtime",
      "input" => "A fox who learns to swim",
      "max_cost_usd" => 5,
      "writers" => writers,
      "speech" => %{
        "model" => "eleven_flash_v2_5",
        "provider_key_id" => Ecto.UUID.generate(),
        "voice" => "reader",
        "voices" => %{"fox" => "f", "owl" => "o"}
      }
    }

    assert {:ok, plan} = Definition.compile(definition)
    assert length(plan.candidates) == 6
    assert Enum.all?(plan.candidates, &(hd(&1.stages)["max_tokens"] == 4096))

    assert Enum.map(plan.candidates, fn c -> hd(c.stages)["system_prompt"] end)
           |> Enum.uniq()
           |> length() == 1

    for writer <- writers do
      assert [single, ensemble] =
               Enum.filter(plan.candidates, &(hd(&1.stages)["model"] == writer["model"]))

      assert List.last(single.stages)["voices"] == %{}
      assert List.last(ensemble.stages)["voices"] == definition["speech"]["voices"]
      assert List.last(ensemble.stages)["seconds"] == 30
    end

    for bad <- [
          %{"concurrency" => 5},
          %{"max_cost_usd" => 0},
          %{"writers" => []},
          %{"speech" => nil},
          %{"speech" => Map.put(definition["speech"], "voices", %{"fox" => "reader"})},
          %{"speech" => Map.put(definition["speech"], "voices", %{"fox" => "a", "Fox" => "b"})},
          %{"secret" => "x"}
        ] do
      assert {:error, _} = Definition.compile(Map.merge(definition, bad))
    end
  end

  test "only known stages can be varied and secrets cannot be embedded as options" do
    stage = %{
      "id" => "write",
      "type" => "text",
      "model" => "a",
      "provider_key_id" => Ecto.UUID.generate()
    }

    base = %{"name" => "Test", "input" => "Hi", "max_cost_usd" => 1, "stages" => [stage]}

    vary = fn overrides ->
      Map.put(base, "variations", [%{"name" => "b", "overrides" => overrides}])
    end

    assert {:ok, %{candidates: [%{stages: [%{"model" => "b"}]}]}} =
             Definition.compile(vary.(%{"write" => %{"model" => "b"}}))

    for invalid <- [
          %{"typo" => %{}},
          %{"write" => %{"api_key" => "secret"}},
          %{"write" => %{"type" => "speech"}},
          %{"write" => %{"max_tokens" => 5000}}
        ] do
      assert {:error, _} = Definition.compile(vary.(invalid))
    end
  end
end
