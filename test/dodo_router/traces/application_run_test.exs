defmodule DodoRouter.Traces.ApplicationRunTest do
  use DodoRouter.DataCase, async: true
  alias DodoRouter.{Agents.Principal, MCP.Tools, AccountsFixtures, RoutersFixtures, Traces.Events}

  setup do
    user = AccountsFixtures.user_fixture()
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)

    Events.ingest(
      a,
      [%{"name" => "story.requested", "occurred_at" => "2026-12-01T12:00:00Z"}],
      "kids"
    )

    Events.ingest(
      b,
      [
        %{
          "name" => "playback.started",
          "occurred_at" => "2026-12-01T12:00:07Z",
          "attributes" => %{"audio_id" => "clip"}
        }
      ],
      "kids"
    )

    agent = fn scopes -> Principal.from_oauth(%{scope: scopes}, user) end
    p = agent.(~w(logs:read logs:read_bodies evals:write))
    {:ok, t, _} = Tools.call(p, "replay_session", %{"session_id" => "kids"})

    args = %{
      "session_id" => "kids",
      "source_digest" => t[:source_digest],
      "name" => "Keep writing",
      "adapter" => "walkbot-1",
      "candidate" => %{
        "session_id" => "kids",
        "mode" => "deterministic",
        "events" => [
          %{
            "id" => "a",
            "name" => "playback.started",
            "offset_ms" => 3000,
            "attributes" => %{"text" => "hidden"}
          },
          %{
            "id" => "b",
            "name" => "playback.interrupted",
            "offset_ms" => 3900,
            "attributes" => %{"audio_id" => "a"}
          },
          %{"id" => "c", "name" => "user.repeated", "offset_ms" => 4000}
        ],
        "comparison" => %{"fake" => 1}
      }
    }

    %{p: p, agent: agent, args: args, a: a}
  end

  test "compares with the actual timeline and limits access to all source routers", ctx do
    read = ctx.agent.(["logs:read"])
    assert {:denied, _} = Tools.call(read, "save_application_experiment", ctx.args)
    assert {:ok, %{events: [play]}, _} = Tools.call(read, "get_playback_history", ctx.args)
    assert play.attributes == %{}
    assert {:ok, %{id: id}, _} = Tools.call(ctx.p, "save_application_experiment", ctx.args)
    assert {:ok, %{result: result}, _} = Tools.call(read, "get_experiment", %{"id" => id})

    assert result["comparison"]["first_playback_ms"] == %{
             "observed" => 7000,
             "alternative" => 3000,
             "delta" => -4000
           }

    refute Jason.encode!(result) =~ "hidden"
    refute Jason.encode!(result) =~ "fake"
    restricted = ctx.agent.(["logs:read", "router:" <> ctx.a.id])
    assert {:error, _} = Tools.call(restricted, "get_experiment", %{"id" => id})
    args = put_in(ctx.args, ["candidate", "events", Access.at(0), "offset_ms"], 3500)
    assert {:ok, %{id: other}, _} = Tools.call(ctx.p, "save_application_experiment", args)

    assert {:ok, %{comparison: %{"first_playback_ms" => %{delta: 500}}}, _} =
             Tools.call(read, "compare_experiments", %{"id" => id, "other_id" => other})

    assert {:error, _} =
             Tools.call(ctx.p, "compare_experiments", %{"id" => id, "other_id" => nil})
  end

  test "reject stale exports, duplicate events and mismatched candidates", ctx do
    for candidate <- [
          %{"session_id" => "other"},
          %{"truncated" => true},
          %{"events" => []},
          %{"events" => [nil]},
          %{"events" => List.duplicate(hd(ctx.args["candidate"]["events"]), 2)}
        ] do
      assert {:error, _} =
               Tools.call(
                 ctx.p,
                 "save_application_experiment",
                 update_in(ctx.args, ["candidate"], &Map.merge(&1, candidate))
               )
    end

    Events.ingest(ctx.a, [%{"name" => "speech.detected"}], "kids")
    assert {:error, msg} = Tools.call(ctx.p, "save_application_experiment", ctx.args)
    assert msg =~ "export"
  end
end
