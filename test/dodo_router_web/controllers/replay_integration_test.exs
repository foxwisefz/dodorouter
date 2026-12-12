for file <- ["dodo_events.ex", "dodo_replay.ex", "walkbot_adapter.ex"] do
  Code.require_file(Path.expand("../../../sdk/elixir/#{file}", __DIR__))
end

defmodule DodoRouterWeb.ReplayIntegrationTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Agents.Principal, MCP.Tools, RoutersFixtures}

  setup :register_and_log_in_user

  test "export through MCP, replay locally and compare with device reports", ctx do
    {router, key} = RoutersFixtures.router_fixture(ctx.user)

    events =
      for {name, ms} <- [
            {"story.requested", 0},
            {"speech.detected", 3000},
            {"story.requested", 4000},
            {"playback.started", 7300}
          ] do
        time = DateTime.add(~U[2026-01-01 00:00:00Z], ms, :millisecond)
        DodoEvents.prepare(name, %{}, occurred_at: DateTime.to_iso8601(time))
      end

    assert %{"accepted" => 4} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{key}")
             |> put_req_header("content-type", "application/json")
             |> post(
               "/r/#{router.slug}/v1/events",
               Jason.encode!(DodoEvents.batch("story", events))
             )
             |> json_response(200)

    agent = Principal.from_oauth(%{scope: ~w(logs:read logs:read_bodies evals:write)}, ctx.user)
    assert {:ok, trace, _} = Tools.call(agent, "replay_session", %{"session_id" => "story"})
    trace = Jason.decode!(Jason.encode!(trace))

    run = fn cancel ->
      request = %{
        "mode" => "counterfactual",
        "trace" => trace,
        "overrides" => %{"cancel_on_speech" => cancel}
      }

      result = WalkbotAdapter.replay!(request)

      args = %{
        "name" => "Cancel #{cancel}",
        "adapter" => "synthetic",
        "session_id" => "story",
        "source_digest" => trace["source_digest"],
        "candidate" => result["candidate"]
      }

      assert {:ok, %{id: id}, _} = Tools.call(agent, "save_application_experiment", args)
      id
    end

    first = run.(true)
    second = run.(false)

    assert {:ok, %{comparison: comparison}, _} =
             Tools.call(agent, "compare_experiments", %{"id" => first, "other_id" => second})

    assert comparison["first_playback_ms"].delta == -4000
    assert comparison["repeated_requests"].delta == -1
    assert {:ok, view, _} = live(ctx.conn, ~p"/experiments/#{second}")
    assert has_element?(view, "#application-results", "-4000")
  end
end
