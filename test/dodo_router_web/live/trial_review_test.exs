defmodule DodoRouterWeb.TrialReviewTest do
  use DodoRouterWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Accounts.Scope,
    Logs.RequestLog,
    Models.Model,
    Pipelines,
    Pipelines.Trials,
    ProvidersFixtures,
    Repo,
    Routers,
    RoutersFixtures
  }

  setup :register_and_log_in_user

  test "replay two cases, listen blind, then explicitly publish just the chosen writer", %{
    user: user,
    conn: conn
  } do
    scope = Scope.for_user(user)
    {router, _} = RoutersFixtures.router_fixture(user)
    {audio, _} = RoutersFixtures.router_fixture(user)
    ids = [router.id, audio.id]
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    speech = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "elevenlabs"})

    for name <- ~w(writer-a writer-b) do
      Repo.insert!(%Model{
        model_id: name,
        display_name: name,
        provider_slug: "openai",
        input_price_per_million: Decimal.new(1),
        output_price_per_million: Decimal.new(2)
      })
    end

    {:ok, step} =
      Routers.create_routing_step(router, %{
        provider: "openai",
        provider_key_id: key.id,
        model: "writer-a",
        position: 0,
        reasoning_effort: "high"
      })

    cases =
      for prompt <- ["Red", "Blue"] do
        writer =
          log(
            router,
            key,
            "writer-a",
            "completion",
            %{
              messages: [
                %{role: "user", content: "Hi"},
                %{role: "assistant", content: "Hello"},
                %{role: "user", content: prompt}
              ]
            },
            %{"step_id" => step.id, "reasoning_effort" => "high"}
          )

        clip =
          log(
            audio,
            speech,
            "eleven_flash_v2_5",
            "speech",
            %{input: "previous", voice: "Max"},
            %{}
          )

        %{"writer_log_id" => writer.id, "speech_log_id" => clip.id}
      end

    for {c, n} <- Enum.with_index(cases) do
      writer = Repo.get!(RequestLog, c["writer_log_id"])
      clip = Repo.get!(RequestLog, c["speech_log_id"])
      session = "story-#{n}"
      writer |> Ecto.Changeset.change(session_id: session) |> Repo.update!()

      clip
      |> Ecto.Changeset.change(
        session_id: session,
        request_headers: Jason.encode!([["x-dodo-parent-span-id", writer.request_id]])
      )
      |> Repo.update!()
    end

    {:ok, editor, _} = live(conn, ~p"/experiments/pipelines/from-traffic")
    render_async(editor, 5000)
    assert has_element?(editor, "#experience-path", "writer-a")
    assert has_element?(editor, "#experience-path", "Max")
    editor |> form("#experience-form", plan: %{model: "writer-b"}) |> render_submit()
    assert has_element?(editor, "#experience-proposal", "4 runs")
    assert has_element?(editor, "#experience-proposal", "Red")
    assert has_element?(editor, "#experience-proposal", "Blue")
    refute Repo.exists?(Pipelines.Experiment)
    editor |> element("#change-plan") |> render_click()
    refute has_element?(editor, "#experience-proposal")

    d = %{
      "name" => "Try B",
      "cases" => cases,
      "candidates" => [
        %{
          "name" => "Challenger",
          "model" => "writer-b",
          "provider_key_id" => key.id,
          "reasoning_effort" => "low"
        }
      ],
      "max_cost_usd" => 5
    }

    assert {:error, _} = Trials.submit(scope, [router.id], d, "save")
    assert {:ok, %{id: draft}} = Trials.submit(scope, ids, d, "save")
    assert {:error, _} = Pipelines.get(scope, [router.id], draft, true)
    assert {:ok, %{candidates: 4}} = Trials.submit(scope, ids, d, "estimate")
    assert {:error, _} = Trials.submit(scope, ids, %{d | "max_cost_usd" => 0.00001}, "run")

    parent = self()
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    Req.Test.set_req_test_to_shared()
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)

      if conn.host == "api.elevenlabs.io" do
        conn
        |> Plug.Conn.put_resp_content_type("audio/pcm")
        |> Plug.Conn.send_resp(200, :binary.copy("a", 480))
      else
        req = Jason.decode!(body)
        send(parent, {:writer, req["model"], Enum.map(req["messages"], & &1["content"])})

        data =
          Jason.encode!(%{
            choices: [%{delta: %{content: "Story."}}],
            usage: %{prompt_tokens: 10, completion_tokens: 2}
          })

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, "data: #{data}\n\ndata: [DONE]\n\n")
      end
    end)

    assert {:ok, %{candidates: 4}} =
             Trials.submit(scope, ids, %{"experiment_id" => draft}, "estimate")

    editor
    |> form("#experience-form", plan: %{model: "writer-b", reasoning_effort: "low"})
    |> render_submit()

    assert {:error, {:live_redirect, %{to: path}}} =
             editor |> element("#run-plan") |> render_click()

    id = Path.basename(path)
    blind = wait(scope, ids, id, 200)
    assert blind["status"] == "completed", inspect(Pipelines.get(scope, ids, id, true))

    for model <- ~w(writer-a writer-b), prompt <- ~w(Red Blue) do
      assert_received {:writer, ^model, ["Hi", "Hello", ^prompt]}
    end

    refute Map.has_key?(blind, "summary")

    for r <- blind["runs"] do
      refute Map.has_key?(r, "variant")
      assert {:ok, <<"RIFF", _::binary>>} = Pipelines.audio(scope, ids, id, r["id"])
      assert {:error, _} = Pipelines.audio(scope, [router.id], id, r["id"])
      assert {:ok, _} = Pipelines.rate(scope, ids, id, r["id"], 4, "", "human")
    end

    {:ok, result} = Pipelines.get(scope, ids, id, true)
    [control, challenger] = result["summary"]
    {:ok, review, _} = live(conn, ~p"/experiments/pipelines/#{id}")
    assert has_element?(review, "#experience-review")
    refute render(review) =~ "writer-b"
    assert {:error, _} = Pipelines.prefer(scope, ids, id, 2, challenger["run_id"])
    assert {:error, _} = Pipelines.prefer(scope, [router.id], id, 1, challenger["run_id"])
    review |> element("#prefer-#{challenger["run_id"]}") |> render_click()
    review |> element("#tie-2") |> render_click()
    {:ok, voted} = Pipelines.get(scope, ids, id, true)

    assert [_, %{"paired" => 2, "wins" => 1, "ties" => 1, "losses" => 0, "rating" => 4.0}] =
             voted["summary"]

    review |> element("#pipeline-reveal") |> render_click()
    assert has_element?(review, "#experience-decision", "Challenger")
    refute render(review) =~ "preference · /5"
    assert {:error, _} = Trials.proposal(scope, ids, id, control["run_id"])
    run = challenger["run_id"]
    assert {:ok, %{"after" => %{"model" => "writer-b"}}} = Trials.proposal(scope, ids, id, run)
    {:ok, app} = DodoRouter.Applications.save(scope, nil, "Walkbot", ids)
    {:ok, scoped, _} = live(conn, ~p"/experiments/pipelines/#{id}?application_id=#{app.id}")
    scoped |> element("#pipeline-reveal") |> render_click()

    {:ok, proposal, _} =
      scoped |> element("#study-review-1") |> render_click() |> follow_redirect(conn)

    assert has_element?(proposal, "#routing-diff", "writer-b")
    assert has_element?(proposal, "#trial-evidence", "1 of 2")
    assert [%{model: "writer-a"}] = Routers.list_routing_steps(router)

    {:ok, receipt, _} =
      proposal |> element("#publish-proposal") |> render_click() |> follow_redirect(conn)

    assert has_element?(receipt, "#trial-evidence", "1 of 2")
    [version] = DodoRouter.Routers.RoutingVersion.history(scope, router.id)
    assert version.source_id == id and version.source_run_id == run
    receipt |> element("#review-rollback") |> render_click()
    receipt |> element("#confirm-rollback") |> render_click() |> follow_redirect(conn)
    {:ok, v, _} = live(conn, ~p"/routers/#{router}?experiment_id=#{id}&run_id=#{run}")
    assert has_element?(v, "#trial-evidence", "Challenger")
    assert [%{model: "writer-a"}] = Routers.list_routing_steps(router)
    v |> element("#apply-routing") |> render_click()
    assert [%{model: "writer-b", reasoning_effort: "low"}] = Routers.list_routing_steps(router)
    assert has_element?(v, "#view-impact")
    assert {:error, msg} = Trials.proposal(scope, ids, id, run)
    assert msg =~ "changed"
  end

  defp wait(scope, ids, id, n) do
    {:ok, result} = Pipelines.get(scope, ids, id, false)

    if result["status"] == "running" and n > 0 do
      Process.sleep(25)
      wait(scope, ids, id, n - 1)
    else
      result
    end
  end

  defp log(router, key, model, type, body, attrs) do
    Repo.insert!(%RequestLog{
      router_id: router.id,
      session_id: "story",
      request_id: Ecto.UUID.generate(),
      inserted_at: DateTime.utc_now(),
      status: "success",
      call_type: type,
      final_model: model,
      final_provider: key.provider_slug,
      request_body: Jason.encode!(body),
      attempted_steps: [Map.merge(%{"status" => "success", "provider_key_id" => key.id}, attrs)]
    })
  end
end
