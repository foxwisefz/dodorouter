defmodule DodoRouter.Traces.ContinuityTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Traces.Continuity

  defp event(id, name, ms, fields, cause \\ nil) do
    %{
      session_id: "s",
      event_id: id,
      name: name,
      occurred_at: DateTime.add(~U[2026-12-22 10:00:00Z], ms, :millisecond),
      cause_id: cause,
      attributes:
        Map.merge(%{"schema" => "continuity.v1", "context_id" => "b", "leg_id" => "leg"}, fields)
    }
  end

  test "resumption attempts, conflicting observations and delayed audits cannot establish a gap" do
    start =
      event("s", "context.started", 0, %{
        "previous_context_id" => "a",
        "connection" => "fresh",
        "resume_requested" => true
      })

    policy =
      event(
        "p",
        "memory.availability",
        0,
        %{
          "source_context_id" => "a",
          "channel" => "transcript",
          "kind" => "policy",
          "eligibility" => "excluded"
        },
        "s"
      )

    assert Continuity.report([policy, start]).status == "risk"
    late = %{policy | occurred_at: DateTime.add(policy.occurred_at, 60, :second)}
    assert Continuity.report([start, late]).status == "unknown"
    assert Continuity.report([start]).status == "unknown"
    assert Continuity.report([policy, start, policy]).status == "unknown"

    assert Continuity.report([policy, put_in(start, [:attributes, "restoration"], "confirmed")]).status ==
             "observed"

    assert Continuity.report([policy, put_in(start, [:attributes, "restoration"], "none")]).status ==
             "gap"

    assert Continuity.report([put_in(policy, [:attributes, "source_context_id"], "other"), start]).status ==
             "unknown"

    assert Continuity.report([%{start | attributes: %{}}, policy]).reconnects == []
  end

  test "only matching revisions and explicitly complete lists support deterministic handoff findings" do
    written = event("w", "memory.written", 1, %{"revision_id" => "r1"})
    recall = event("r", "memory.recall.requested", 2, %{"expected_revision_id" => "r1"})
    indexed = event("i", "memory.indexed", 3, %{"revision_id" => "r1"})
    result = event("t", "memory.recall.completed", 4, %{"selected_ids" => ["r1"]}, "r")

    supplied =
      event("s", "memory.supplied", 6, %{"supplied_ids" => ["r0"], "complete" => true}, "t")

    corrected = event("c", "memory.corrected", 5, %{"supersedes" => "r0", "revision_id" => "r1"})
    rows = [written, recall, indexed, result, corrected, supplied]

    assert Enum.map(Continuity.report(rows).issues, & &1.kind) |> Enum.sort() ==
             ~w(indexing_race omitted_selection stale_revision)

    refute Enum.any?(
             Continuity.report([
               written,
               recall,
               put_in(indexed, [:attributes, "revision_id"], "r2"),
               result,
               put_in(supplied, [:attributes, "complete"], false)
             ]).issues
           )
  end
end
