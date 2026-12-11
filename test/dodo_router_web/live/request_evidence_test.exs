defmodule DodoRouterWeb.RequestEvidenceTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import DodoRouter.LogsFixtures
  import DodoRouter.RoutersFixtures

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = router_fixture(user)
    %{router: router}
  end

  defp attempt(extra) do
    Map.merge(%{"provider" => "openai", "model" => "example", "status" => "success"}, extra)
  end

  test "changes compare nested fields against each outbound body and distinguish null from absence",
       %{conn: conn, router: router} do
    body = %{"messages" => [%{"role" => "user", "content" => "one"}], "flag" => nil}

    sent =
      put_in(body, ["messages", Access.at(0), "content"], "two")
      |> Map.delete("flag")
      |> Map.put("temperature", 0.7)

    log =
      log_fixture(router, %{
        request_body: Jason.encode!(body),
        attempted_steps: [
          attempt(%{"status" => "error", "outbound_body" => Jason.encode!(sent)}),
          attempt(%{"outbound_body" => Jason.encode!(body)})
        ]
      })

    {:ok, conversation, _} = live(conn, ~p"/logs/#{log.id}")
    refute has_element?(conversation, "#fidelity-clean", "Passed through unchanged")
    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}?tab=changes")
    assert has_element?(view, "#field-diff", "/messages/0/content")
    assert has_element?(view, "#baseline-body", "one")
    assert has_element?(view, "#outbound-body", "two")
    assert has_element?(view, "#field-diff", "null")
    assert has_element?(view, "#field-diff", "Absent")
    assert has_element?(view, "#field-diff", "sampling")
    view |> element("#compare-attempt-1") |> render_click()
    assert has_element?(view, "#outbound-body", "one")
    refute has_element?(view, "#field-diff", "/messages/0/content")
  end

  test "missing captures never imply a deletion and masked headers are not disclosed", %{
    conn: conn,
    router: router
  } do
    log =
      log_fixture(router, %{
        request_body: ~s({"x":"... [truncated]","_truncation_flags":["request_text_truncated"]}),
        request_headers: ~s([["Authorization","private-test-value"]]),
        attempted_steps: [attempt(%{"outbound_headers" => [["authorization", "[REDACTED]"]]})]
      })

    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}?tab=changes")
    assert has_element?(view, "#outbound-body", "Unavailable")
    assert has_element?(view, "#request-comparison", "truncated")
    assert has_element?(view, "#request-comparison", "[REDACTED]")
    refute has_element?(view, "#request-comparison", "private-test-value")
    refute has_element?(view, "#field-diff", "Removed")
  end

  test "diffs preserve JSON types, escape path components and stop at the display limit" do
    fields = Map.new(1..250, fn n -> {"z#{n}", n} end)
    body = %{"a/b~c" => true, "cache_control" => "ephemeral"}
    changed = Map.merge(fields, %{"a/b~c" => "true", "cache_control" => "disabled"})
    log = %{request_body: Jason.encode!(body), request_headers: nil}

    [diff, _] =
      DodoRouter.Logs.RequestComparison.compare(log, %{"outbound_body" => Jason.encode!(changed)})

    assert length(diff.rows) == 200
    assert diff.more?

    assert [%{path: "/a~1b~0c", before: "true", after: ~s("true")}, %{impact: impact} | _] =
             diff.rows

    assert impact =~ "Cache reuse"
  end

  test "an older attempt with duration only has no invented start", %{conn: conn, router: router} do
    log = log_fixture(router, %{attempted_steps: [attempt(%{"latency_ms" => 420})]})
    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}?tab=trace")
    assert has_element?(view, "#waterfall-0[data-duration='420']")
    refute has_element?(view, "#waterfall-0[data-offset]")
  end

  test "recorded clock positions preserve gaps, while older logs avoid invented timing", %{
    conn: conn,
    router: router
  } do
    log =
      log_fixture(router, %{
        latency_ms: 1000,
        attempted_steps: [
          attempt(%{
            "status" => "error",
            "started_at_ms" => 1200,
            "finished_at_ms" => 1450,
            "latency_ms" => 250
          }),
          attempt(%{"started_at_ms" => 1700, "finished_at_ms" => 2200, "latency_ms" => 500})
        ]
      })

    {:ok, view, _} = live(conn, ~p"/logs/#{log.id}?tab=trace")
    assert has_element?(view, "#waterfall-1[data-offset='500'][data-duration='500']")
    assert has_element?(view, "#route-overview", "250ms")
    legacy = log_fixture(router, %{attempted_steps: [attempt(%{})]})
    {:ok, older, _} = live(conn, ~p"/logs/#{legacy.id}?tab=trace")
    assert has_element?(older, "#route-overview", "Timing unavailable")
    refute has_element?(older, "#waterfall-0")
  end
end
