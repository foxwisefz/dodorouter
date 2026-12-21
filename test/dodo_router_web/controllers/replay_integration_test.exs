for file <- ["dodo_events.ex", "dodo_replay.ex", "walkbot_adapter.ex"] do
  Code.require_file(Path.expand("../../../sdk/elixir/#{file}", __DIR__))
end

defmodule DodoRouterWeb.ReplayIntegrationTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Agents.Principal, MCP.Tools, RoutersFixtures}

  setup :register_and_log_in_user

  test "reconnect evidence survives delayed delivery, retries and MCP export", ctx do
    {router, key} = RoutersFixtures.router_fixture(ctx.user)
    {batches, _} = Code.eval_file(Path.expand("../../../sdk/elixir/reconnect.exs", __DIR__))
    [live, device, audit] = batches

    send_batch = fn batch ->
      build_conn()
      |> put_req_header("authorization", "Bearer #{key}")
      |> put_req_header("content-type", "application/json")
      |> post("/r/#{router.slug}/v1/events", Jason.encode!(batch))
      |> json_response(200)
    end

    assert %{"accepted" => 4} = send_batch.(live)
    assert %{"accepted" => 1} = send_batch.(audit)
    assert %{"accepted" => 1} = send_batch.(device)
    assert %{"duplicates" => 1} = send_batch.(audit)
    args = %{"session_id" => live["session_id"]}

    read = fn scopes ->
      agent = Principal.from_oauth(%{scope: scopes}, ctx.user)
      assert {:ok, trace, _} = Tools.call(agent, "get_application_events", args)
      trace.events
    end

    assert Enum.all?(read.(~w(logs:read)), &(&1.attributes == %{}))
    events = read.(~w(logs:read logs:read_bodies))
    assert length(events) == 6

    %{"e2" => timeout, "e3" => lost, "e4" => fresh, "e5" => policy, "e6" => counts} =
      Map.new(events, &{&1.event_id, &1})

    assert fresh.attributes["connection"] == "fresh"
    assert fresh.attributes["previous_context_id"] == lost.attributes["context_id"]
    assert policy.attributes["source_context_id"] == lost.attributes["context_id"]
    assert lost.cause_id == timeout.event_id
    assert fresh.cause_id == lost.event_id
    assert fresh.offset_ms - timeout.offset_ms == 5400
    assert fresh.attributes["restoration"] == "unknown"
    assert policy.cause_id == fresh.event_id
    assert policy.attributes["eligibility"] == "excluded"
    refute Map.has_key?(policy.attributes, "passages")
    assert counts.cause_id == policy.event_id
    assert counts.attributes["measurement"] == "retrospective"

    assert %{"passages" => 20, "embedded" => 20} = counts.attributes

    assert counts.offset_ms > fresh.offset_ms
  end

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
