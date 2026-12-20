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
      router: router,
      speech_router: other,
      key: key,
      eval_only: principal.(router, ~w(evals:read)),
      reader: principal.(router, ~w(evals:read logs:read logs:read_bodies)),
      writer: principal.(router, ~w(evals:read evals:write logs:read)),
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

  test "traffic discovery and routing previews require body access and never apply changes",
       ctx do
    for name <-
          ~w(compare_experiences list_pipeline_sources trial_from_traffic preview_routing_change) do
      assert %{scopes: scopes} = Tools.definition(name)
      assert "evals:read" in scopes
      assert {:denied, error} = Tools.call(ctx.writer, name, %{})
      assert error =~ "logs:read_bodies"
    end

    assert {:error, _} =
             Tools.call(ctx.reader, "list_pipeline_sources", %{"router" => "unrecognized slug"})

    assert {:ok, %{sources: []}, %{returned_bodies: true}} =
             Tools.call(ctx.reader, "list_pipeline_sources", %{})

    args = %{"experiment_id" => Ecto.UUID.generate(), "run_id" => Ecto.UUID.generate()}
    assert {:error, _} = Tools.call(ctx.reader, "preview_routing_change", args)
    refute Map.has_key?(Tools.definition("preview_routing_change").schema["properties"], "apply")
  end

  test "evaluation access alone cannot read a trial, reveal its prompt or download audio", ctx do
    args = %{
      "experiment_id" => Ecto.UUID.generate(),
      "run_id" => Ecto.UUID.generate(),
      "reveal" => true
    }

    for name <-
          ~w(list_pipeline_experiments list_pipeline_sources trial_from_traffic preview_routing_change get_pipeline_results compare_pipeline_runs get_pipeline_artifact) do
      assert {:denied, _} = Tools.call(ctx.eval_only, name, Map.put(args, "action", "estimate"))
    end

    for name <- ~w(get_pipeline_results compare_pipeline_runs) do
      assert {:denied, message} = Tools.call(ctx.limited, name, args)
      assert message =~ "logs:read_bodies"
    end

    assert {:denied, message} = Tools.call(ctx.reader, "get_pipeline_artifact", args)
    assert message =~ "logs:read_audio"
  end

  test "a grant narrowed to the writing router loses even generated audio from a cross-router trial",
       ctx do
    exp =
      Repo.insert!(%DodoRouter.Pipelines.Experiment{
        name: "Private",
        router_id: ctx.router.id,
        source_router_ids: [ctx.router.id, ctx.speech_router.id],
        definition: %{},
        status: "completed"
      })

    run =
      Repo.insert!(%DodoRouter.Pipelines.Run{
        experiment_id: exp.id,
        name: "Reader",
        label: "A",
        status: "completed",
        wav: "RIFF"
      })

    args = %{"experiment_id" => exp.id, "run_id" => run.id}
    both = %{ctx.owner | router_ids: exp.source_router_ids}
    assert {:ok, {:audio, "RIFF", _}, _} = Tools.call(both, "get_pipeline_artifact", args)
    assert {:ok, %{experiments: []}, _} = Tools.call(ctx.owner, "list_pipeline_experiments", %{})

    for name <- ~w(get_pipeline_results compare_pipeline_runs get_pipeline_artifact) do
      assert {:error, _} = Tools.call(ctx.owner, name, args)
    end
  end

  test "readers can estimate, but only writers can save or run traffic trials", ctx do
    for action <- ~w(save run) do
      assert {:denied, error} =
               Tools.call(ctx.reader, "trial_from_traffic", %{"action" => action})

      assert error =~ "evals:write"
    end

    for action <- ~w(estimate save run) do
      grant = if action == "estimate", do: ctx.reader, else: ctx.owner

      assert {:error, _} =
               Tools.call(grant, "trial_from_traffic", %{
                 "action" => action,
                 "experiment_id" => Ecto.UUID.generate()
               })
    end

    assert {:error, _} = Tools.call(ctx.owner, "trial_from_traffic", %{"action" => "apply"})
  end

  test "opportunities are discoverable, scoped and produce a dry-run estimate on the pinned example",
       ctx do
    scope = DodoRouter.Accounts.Scope.for_user(ctx.owner.user)

    {:ok, app} =
      DodoRouter.Applications.save(scope, nil, "Stories", [ctx.router.id, ctx.speech_router.id])

    args = %{"application_id" => app.id}
    %{log: log} = traffic(ctx)
    name = "list_opportunities"

    assert Enum.find(Tools.list(ctx.eval_only), &(&1.name == name)).description =~ "UNAVAILABLE"
    assert {:denied, _} = Tools.call(ctx.eval_only, name, args)
    assert {:ok, %{guide: guide}, _} = Tools.call(ctx.reader, "get_guide", %{})
    assert guide =~ name

    for scopes <- [~w(logs:read), ~w(logs:read evals:read), ~w(logs:read logs:read_bodies)] do
      limited = %{ctx.reader | scopes: scopes}

      assert {:ok, %{"trial_access" => false, "opportunities" => []}, _} =
               Tools.call(limited, name, Map.put(args, "include_trials", true))
    end

    assert {:ok, %{"trial_access" => true, "opportunities" => []}, _} =
             Tools.call(ctx.other, name, args)

    assert {:ok, %{"trial_access" => true, "opportunities" => [trial | _]} = result, meta} =
             Tools.call(ctx.reader, name, args)

    assert meta.target_id == app.id
    refute meta.returned_bodies
    refute Jason.encode!(result) =~ "Lunchbox train"

    assert %{"tool" => "trial_from_traffic", "arguments" => %{"action" => "estimate"} = params} =
             trial["next_call"]

    assert [%{"writer_log_id" => writer_id}] = params["cases"]
    assert writer_id == log.id
    assert {:ok, %{candidates: 2}, _} = Tools.call(ctx.reader, "trial_from_traffic", params)

    assert {:denied, _} =
             Tools.call(ctx.reader, "trial_from_traffic", Map.put(params, "action", "run"))

    {:ok, restricted} = DodoRouter.Applications.save(scope, nil, "Private", [ctx.router.id])
    foreign = Principal.from_oauth(%{scope: ["logs:read"]}, AccountsFixtures.user_fixture())
    assert {:error, _} = Tools.call(foreign, name, args)
    assert {:error, _} = Tools.call(ctx.other, name, %{"application_id" => restricted.id})

    for invalid <- [
          %{},
          %{"application_id" => "bad"},
          %{"application_id" => Ecto.UUID.generate()}
        ] do
      assert {:error, _} = Tools.call(ctx.reader, name, invalid)
    end
  end

  test "logs-only access drills into a measured regression with the suggested arguments", ctx do
    scope = DodoRouter.Accounts.Scope.for_user(ctx.owner.user)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Signals", [ctx.router.id])
    p = %{ctx.reader | scopes: ["logs:read"]}

    for hours <- [-25, -1], i <- 1..20 do
      Repo.insert!(%DodoRouter.Logs.RequestLog{
        inserted_at: DateTime.add(DateTime.utc_now(), hours, :hour),
        router_id: ctx.router.id,
        request_id: Ecto.UUID.generate(),
        status: if(hours == -1 and i <= 6, do: "error", else: "success"),
        request_body: "private prompt"
      })
    end

    assert {:ok, %{"opportunities" => [%{"kind" => "failure", "next_call" => call}]} = payload, _} =
             Tools.call(p, "list_opportunities", %{"application_id" => app.id})

    refute Jason.encode!(payload) =~ "private prompt"
    assert call["tool"] == "list_logs"
    assert {:ok, %{total: 6}, _} = Tools.call(p, call["tool"], call["arguments"])
    previous = hd(payload["opportunities"])["previous_call"]
    assert previous["arguments"]["until"] == call["arguments"]["since"]
    assert {:ok, %{total: 0}, _} = Tools.call(p, previous["tool"], previous["arguments"])
  end

  defp traffic(ctx) do
    for id <- ["traffic-control", "traffic-candidate"] do
      {:ok, _} =
        DodoRouter.Models.create_model(%{
          provider_slug: "openai",
          model_id: id,
          display_name: id,
          input_price_per_million: 1,
          output_price_per_million: 2
        })
    end

    log =
      Repo.insert!(%DodoRouter.Logs.RequestLog{
        inserted_at: DateTime.utc_now(),
        router_id: ctx.router.id,
        request_id: Ecto.UUID.generate(),
        status: "success",
        final_provider: "openai",
        final_model: "traffic-control",
        session_id: "walk",
        call_type: "completion",
        attempted_steps: [
          %{
            "status" => "success",
            "step_id" => Ecto.UUID.generate(),
            "provider_key_id" => ctx.key.id
          }
        ],
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "Lunchbox train"}]})
      })

    %{log: log}
  end

  test "speech without a direct link requires an explicit authorized voice and a fresh estimate",
       ctx do
    traffic(ctx)
    both = %{ctx.owner | router_ids: [ctx.router.id, ctx.speech_router.id]}

    speech =
      ProvidersFixtures.provider_key_fixture(ctx.owner.user, %{provider_slug: "elevenlabs"})

    clip =
      DodoRouter.LogsFixtures.log_with_session(ctx.speech_router, "unrelated", %{
        call_type: "speech",
        final_provider: "elevenlabs",
        final_model: "eleven_flash_v2_5",
        attempted_steps: [%{"status" => "success", "provider_key_id" => speech.id}],
        request_body: Jason.encode!(%{voice: "Max", input: "Do not return this text."})
      })

    assert {:ok, %{voices: []}, _} = Tools.call(ctx.owner, "compare_experiences", %{})

    assert {:ok, %{voices: [voice], experiences: [%{"speech" => nil}]}, _} =
             Tools.call(both, "compare_experiences", %{})

    assert voice["id"] == clip.id
    refute Jason.encode!(voice) =~ "Do not return"
    args = %{"action" => "estimate", "model" => "traffic-candidate"}

    assert {:ok, %{estimate_id: text_id, proposal: text}, _} =
             Tools.call(both, "compare_experiences", args)

    refute text["voice_log_id"]
    args = Map.put(args, "voice_log_id", clip.id)
    assert {:error, _} = Tools.call(ctx.owner, "compare_experiences", args)

    assert {:ok, %{estimate_id: audio_id, voice: ^voice}, _} =
             Tools.call(both, "compare_experiences", args)

    refute audio_id == text_id

    assert {:error, _} =
             Tools.call(
               both,
               "compare_experiences",
               Map.merge(args, %{"action" => "save", "estimate_id" => text_id})
             )

    assert {:ok, %{id: id}, _} =
             Tools.call(
               both,
               "compare_experiences",
               Map.merge(args, %{"action" => "save", "estimate_id" => audio_id})
             )

    newer = Ecto.put_meta(clip, state: :built)

    Repo.insert!(%{
      newer
      | id: Ecto.UUID.generate(),
        request_id: Ecto.UUID.generate(),
        inserted_at: DateTime.add(clip.inserted_at, 1, :second)
    })

    assert {:ok, %{voices: [latest]}, _} = Tools.call(both, "compare_experiences", %{})
    refute latest["id"] == clip.id

    reuse = %{"action" => "estimate", "experiment_id" => id}
    assert {:ok, %{voice: ^voice}, _} = Tools.call(both, "trial_from_traffic", reuse)
    assert {:error, _} = Tools.call(ctx.owner, "trial_from_traffic", reuse)
  end

  test "experience estimates are scoped and tied to the approved comparison", ctx do
    %{log: log} = traffic(ctx)
    args = %{"router" => ctx.router.slug, "action" => "estimate", "model" => "traffic-candidate"}
    assert {:denied, _} = Tools.call(ctx.other, "compare_experiences", args)

    assert {:ok, %{experiences: [journey]}, %{returned_bodies: true}} =
             Tools.call(ctx.reader, "compare_experiences", %{})

    assert journey["model"] == "traffic-control"

    assert {:ok,
            %{
              estimate_id: id,
              candidates: 2,
              cases: 1,
              proposal: proposal,
              samples: [%{"preview" => "Lunchbox train"}]
            }, _} =
             Tools.call(ctx.reader, "compare_experiences", args)

    assert hd(proposal["candidates"])["provider_key_id"] == ctx.key.id
    save = Map.merge(args, %{"estimate_id" => id, "action" => "save"})
    run = Map.put(save, "action", "run")

    for params <- [save, run],
        do: assert({:denied, _} = Tools.call(ctx.reader, "compare_experiences", params))

    assert {:error, _} = Tools.call(ctx.owner, "compare_experiences", run)

    assert {:error, _} =
             Tools.call(
               ctx.owner,
               "compare_experiences",
               Map.merge(run, %{"approved" => true, "max_cost_usd" => 3})
             )

    assert {:ok, %{status: "draft"}, _} = Tools.call(ctx.owner, "compare_experiences", save)

    other = Ecto.put_meta(log, state: :built)

    Repo.insert!(%{
      other
      | id: Ecto.UUID.generate(),
        request_id: Ecto.UUID.generate(),
        session_id: "other",
        final_model: "other-writer"
    })

    assert {:error, message} = Tools.call(ctx.reader, "compare_experiences", args)
    assert message =~ "journey_id"

    assert {:ok, %{estimate_id: ^id}, _} =
             Tools.call(
               ctx.reader,
               "compare_experiences",
               Map.put(args, "journey_id", journey["id"])
             )
  end

  test "a scoped reader can discover and price a case, and a writer can save and reuse it", ctx do
    %{log: log} = traffic(ctx)
    filter = %{"session_id" => "walk"}
    assert {:ok, %{sources: [row]}, _} = Tools.call(ctx.reader, "list_pipeline_sources", filter)
    assert row["id"] == log.id
    assert row["preview"] == "Lunchbox train"
    assert {:ok, %{sources: []}, _} = Tools.call(ctx.other, "list_pipeline_sources", filter)

    args = %{
      "action" => "estimate",
      "name" => "Compare writers",
      "objective" => "Prefer a faster start",
      "max_cost_usd" => 2,
      "cases" => [%{"writer_log_id" => log.id}],
      "candidates" => [
        %{"name" => "Challenger", "model" => "traffic-candidate", "provider_key_id" => ctx.key.id}
      ]
    }

    assert {:error, _} = Tools.call(ctx.other, "trial_from_traffic", args)
    assert {:ok, %{candidates: 2}, _} = Tools.call(ctx.reader, "trial_from_traffic", args)

    assert {:ok, %{id: id, status: "draft"}, %{target_id: id}} =
             Tools.call(ctx.owner, "trial_from_traffic", %{args | "action" => "save"})

    assert {:ok, %{candidates: 2}, _} =
             Tools.call(ctx.reader, "trial_from_traffic", %{
               "action" => "estimate",
               "experiment_id" => id
             })

    assert {:error, _} =
             Tools.call(ctx.writer, "run_pipeline_experiment", %{"experiment_id" => id})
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
