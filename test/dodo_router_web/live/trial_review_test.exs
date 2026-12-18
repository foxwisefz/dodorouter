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

    assert {:ok, %{id: id}} = Trials.submit(scope, ids, %{"experiment_id" => draft}, "run")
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
    assert {:error, _} = Trials.proposal(scope, ids, id, control["run_id"])
    run = challenger["run_id"]
    assert {:ok, %{"after" => %{"model" => "writer-b"}}} = Trials.proposal(scope, ids, id, run)
    {:ok, v, _} = live(conn, ~p"/routers/#{router}?experiment_id=#{id}&run_id=#{run}")
    assert has_element?(v, "#trial-evidence", "Challenger")
    assert [%{model: "writer-a"}] = Routers.list_routing_steps(router)
    v |> element("#apply-routing") |> render_click()
    assert [%{model: "writer-b", reasoning_effort: "low"}] = Routers.list_routing_steps(router)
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
