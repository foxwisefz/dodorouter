defmodule DodoRouterWeb.MemoryTest do
  use DodoRouterWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Accounts.Scope,
    Agents.Principal,
    Applications,
    MCP.Tools,
    Models,
    ProvidersFixtures,
    RoutersFixtures,
    Traces.Events
  }

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    {batches, _} = Code.eval_file(Path.expand("../../../sdk/elixir/reconnect.exs", __DIR__))

    for batch <- batches do
      {:ok, _} = Events.ingest(router, batch["events"], "s_82")
    end

    {:ok, app} = Applications.save(Scope.for_user(user), nil, "Walkbot", [router.id])
    agent = Principal.from_oauth(%{scope: ~w(logs:read logs:read_bodies evals:write)}, user)
    %{router: router, agent: agent, app: app}
  end

  test "a developer can investigate a fresh reconnect without mistaking a later audit for live coverage",
       c do
    {:ok, home, _} = live(c.conn, "/applications/#{c.app.id}")
    {:ok, flow, _} = live(c.conn, "/applications/#{c.app.id}/flow")
    assert has_element?(flow, "#flow-memory a", "Inspect memory")
    assert has_element?(home, "#app-conversations a[href*='#memory']", "Continuity risk")
    {:ok, v, _} = live(c.conn, "/sessions/s_82/timeline?application_id=#{c.app.id}")
    assert has_element?(v, "#memory", "Context continuity at risk")
    assert has_element?(v, "#memory", "5.4 s")
    assert has_element?(v, "#memory", "20 of 20")
    assert has_element?(v, "#memory", "Indexing at reconnect is unknown")
    assert has_element?(v, "#memory", "Restoration unknown")
    assert has_element?(v, "#memory", "No inference")

    assert {:ok, report, _} =
             Tools.call(c.agent, "get_memory_findings", %{"session_id" => "s_82"})

    assert [
             %{
               status: "risk",
               recovery_ms: 5400,
               restoration: "unknown",
               audit: %{embedded: 20},
               at_reconnect: nil
             }
           ] = report.reconnects

    limited = Principal.from_oauth(%{scope: ~w(logs:read)}, c.user)
    assert {:denied, _} = Tools.call(limited, "get_memory_findings", %{"session_id" => "s_82"})
  end

  test "paid investigation requires priced owned key, explicit evidence, budget and a matching preview",
       c do
    key = ProvidersFixtures.provider_key_fixture(c.user, %{provider_slug: "openai"})

    {:ok, _} =
      Models.create_model(%{
        provider_slug: "openai",
        model_id: "judge-test",
        display_name: "Judge",
        input_price_per_million: 1,
        output_price_per_million: 2
      })

    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)
    pid = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(pid, {:judge, Jason.decode!(body)})

      content =
        Jason.encode!(%{
          verdict: "relevant",
          suspected_issues: ["unsupported_memory"],
          explanation: "Earlier lesson contains the word.",
          evidence_ids: ["history", "question"]
        })

      Req.Test.json(conn, %{
        choices: [%{message: %{content: content}}],
        usage: %{prompt_tokens: 50, completion_tokens: 30}
      })
    end)

    args = %{
      "session_id" => "s_82",
      "provider_key_id" => key.id,
      "model" => "judge-test",
      "criteria" => "Was context relevant?",
      "budget_usd" => 0.05,
      "history" => "lesson: spoon",
      "question" => "Repeat it",
      "answer" => "What?"
    }

    assert {:error, _} = Tools.call(c.agent, "preview_memory_judge", Map.delete(args, "history"))

    assert {:error, _} =
             Tools.call(c.agent, "preview_memory_judge", %{args | "budget_usd" => 0.000001})

    {other, _} = RoutersFixtures.router_fixture(c.user)

    restricted = %{
      c.agent
      | all_routers: false,
        router_ids: [other.id],
        scopes: c.agent.scopes ++ ["evals:read"]
    }

    assert {:error, _} = Tools.call(restricted, "get_memory_findings", %{"session_id" => "s_82"})
    assert {:error, _} = Tools.call(restricted, "preview_memory_judge", args)

    assert {:denied, _} =
             Tools.call(
               %{c.agent | scopes: ["logs:read", "logs:read_bodies"]},
               "run_memory_judge",
               args
             )

    assert {:ok, quote, _} = Tools.call(c.agent, "preview_memory_judge", args)
    assert quote.estimate_usd > 0
    run = Map.put(args, "preview_id", quote.preview_id)
    assert {:error, _} = Tools.call(c.agent, "run_memory_judge", run)
    run = Map.put(run, "confirm_paid", true)
    assert {:error, _} = Tools.call(c.agent, "run_memory_judge", %{run | "answer" => "changed"})
    refute_received {:judge, _}
    assert {:ok, result, _} = Tools.call(c.agent, "run_memory_judge", run)
    assert_received {:judge, %{"messages" => [_, %{"content" => body}]}}
    assert body =~ "lesson: spoon"
    refute body =~ "mic_ack_timeout"
    assert result.verdict == "relevant"
    assert result.suspected_issues == ["unsupported_memory"]

    assert {:ok, %{reviews: []}, _} =
             Tools.call(restricted, "list_memory_reviews", %{"session_id" => "s_82"})

    assert {:error, _} =
             DodoRouter.Traces.MemoryReview.review(
               Scope.for_user(c.user),
               [other.id],
               "s_82",
               result.id,
               "agree"
             )

    assert_in_delta result.cost_usd, 0.00011, 0.0000001
    assert {:error, _} = Tools.call(c.agent, "run_memory_judge", run)
    refute_received {:judge, _}
    {:ok, view, _} = live(c.conn, "/sessions/s_82/timeline")
    assert has_element?(view, "#memory-reviews", "Earlier lesson")
    view |> element("#memory-reviews button", "Agree") |> render_click()
    assert has_element?(view, "#memory-reviews button[aria-pressed=true]", "Agree")
    view |> element("#open-memory-judge") |> render_click()

    view
    |> element("#judge_provider_key_id")
    |> render_change(%{"judge" => %{"provider_key_id" => key.id}})

    assert has_element?(view, "#memory-models option[value='judge-test']")
    view |> form("#memory-judge", judge: Map.delete(args, "session_id")) |> render_submit()
    assert has_element?(view, "#memory-preview", "Only these four fields")
    refute_received {:judge, _}
    view |> element("#run-memory-judge") |> render_click()
    render_async(view, 3000)
    assert_received {:judge, _}
    assert has_element?(view, "#memory-reviews", "Earlier lesson")

    assert {:ok, %{reviews: [_, _]}, _} =
             Tools.call(
               Principal.from_oauth(%{scope: ~w(logs:read logs:read_bodies evals:read)}, c.user),
               "list_memory_reviews",
               %{"session_id" => "s_82"}
             )
  end
end
