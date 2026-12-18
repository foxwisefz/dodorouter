defmodule DodoRouter.Pipelines.ToolsTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{
    AccountsFixtures,
    Agents.Principal,
    MCP.Tools,
    ProvidersFixtures,
    RoutersFixtures
  }

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    {other, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})

    definition = %{
      "name" => "A fair comparison",
      "input" => "Tell a tiny story",
      "stages" => [
        %{
          "id" => "writer",
          "type" => "text",
          "provider_key_id" => key.id,
          "model" => "gpt-4o-mini"
        }
      ],
      "variations" => [%{"name" => "Baseline", "overrides" => %{}}],
      "concurrency" => 1,
      "max_cost_usd" => 1
    }

    principal = fn router, scopes ->
      Principal.from_oauth(%{scope: ["router:" <> router.id | scopes]}, user)
    end

    all = ~w(evals:read evals:write logs:read logs:read_bodies logs:read_audio)

    %{
      args: %{"definition" => definition},
      owner: principal.(router, all),
      other: principal.(other, all),
      limited: principal.(router, ~w(logs:read evals:read))
    }
  end

  test "the catalogue describes all pipeline actions and their permissions", ctx do
    names =
      ~w(create_pipeline_experiment run_pipeline_experiment get_pipeline_results compare_pipeline_runs rate_pipeline_run estimate_pipeline_cost cancel_pipeline_experiment get_pipeline_artifact list_pipeline_experiments)

    for name <- names, do: assert(Tools.definition(name))

    for name <- names -- ~w(list_pipeline_experiments estimate_pipeline_cost) do
      assert {:denied, _} = Tools.call(ctx.limited, name, %{})
    end

    assert {:error, _} = Tools.call(ctx.owner, "run_pipeline_experiment", %{})

    assert {:error, _} =
             Tools.call(
               ctx.owner,
               "run_pipeline_experiment",
               Map.put(ctx.args, "experiment_id", Ecto.UUID.generate())
             )
  end

  test "a read-only grant can preview six samples without starting a job", ctx do
    speech =
      ProvidersFixtures.provider_key_fixture(ctx.owner.user, %{provider_slug: "elevenlabs"})

    [stage] = ctx.args["definition"]["stages"]

    writers =
      for model <- ["writer-1", "writer-2", "writer-3"] do
        %{
          "provider_key_id" => stage["provider_key_id"],
          "model" => model,
          "usd_per_million_input_tokens" => 2,
          "usd_per_million_output_tokens" => 5
        }
      end

    story = %{
      "name" => "Listening test",
      "input" => "Tell a story about a fox.",
      "template" => "storytelling",
      "max_cost_usd" => 10,
      "writers" => writers,
      "speech" => %{
        "provider_key_id" => speech.id,
        "model" => "eleven_flash_v2_5",
        "voice" => "narratorVoice",
        "voices" => %{"fox" => "characterVoice"}
      }
    }

    assert {:ok, %{candidates: 6, estimated_max_usd: price}, _} =
             Tools.call(ctx.limited, "estimate_pipeline_cost", %{"definition" => story})

    assert is_number(price) and price > 0

    assert {:ok, %{experiments: [], speech_connections: [connection]}, _} =
             Tools.call(ctx.limited, "list_pipeline_experiments", %{})

    assert connection.provider_key_id == speech.id
  end

  test "a draft is scoped, discoverable and blind until revealed", ctx do
    assert {:ok, %{id: id, status: "draft", url: url}, %{target_id: id}} =
             Tools.call(ctx.owner, "create_pipeline_experiment", ctx.args)

    assert url =~ "/experiments/pipelines/#{id}"
    args = %{"experiment_id" => id}

    assert {:ok, %{experiments: [%{id: ^id}]}, _} =
             Tools.call(ctx.limited, "list_pipeline_experiments", %{})

    assert {:ok, %{experiments: []}, _} = Tools.call(ctx.other, "list_pipeline_experiments", %{})

    for tool <- ~w(get_pipeline_results compare_pipeline_runs run_pipeline_experiment) do
      assert {:error, _} = Tools.call(ctx.other, tool, args)
    end

    assert {:ok, blind, %{returned_bodies: true}} =
             Tools.call(ctx.owner, "compare_pipeline_runs", args)

    refute blind["definition"]

    assert {:ok, result, _} =
             Tools.call(ctx.owner, "get_pipeline_results", Map.put(args, "reveal", true))

    assert result["definition"]["input"] == ctx.args["definition"]["input"]
  end
end
