defmodule DodoRouterWeb.LogFiltersLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import DodoRouter.LogsFixtures
  import DodoRouter.RoutersFixtures
  alias DodoRouter.Logs.PendingLog

  setup :register_and_log_in_user

  test "exact outcome, range and favorite apply on mount, receipt and favorite changes", %{
    conn: conn,
    user: user
  } do
    {router, _} = router_fixture(user)
    attrs = %{status: "fallback", favorite: true}
    matching = log_fixture(router, attrs)
    success = log_fixture(router, %{status: "success", favorite: true})

    older =
      log_fixture(router, attrs)
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -2, :hour))
      |> DodoRouter.Repo.update!()

    path = ~p"/logs?status=fallback&favorites=true&range=1h"
    {:ok, view, _} = live(conn, path)
    assert has_element?(view, "#logs-#{matching.id}")
    refute has_element?(view, "#logs-#{older.id}")
    refute has_element?(view, "#logs-#{success.id}")
    assert has_element?(view, "#logs-count", "1 request")

    new = log_fixture(router, attrs)
    log_fixture(router, %{status: "fallback", favorite: false})
    log_fixture(router, %{status: "error", favorite: true})
    send(view.pid, {:log_created, older})
    assert has_element?(view, "#logs-#{new.id}")
    assert has_element?(view, "#logs-count", "2 requests")
    render_click(view, "toggle_favorite", %{id: new.id})
    refute has_element?(view, "#logs-#{new.id}")
    refute has_element?(view, "#logs-#{older.id}")
    refute has_element?(view, "#logs-#{success.id}")
    assert has_element?(view, "#logs-count", "1 request")
  end

  test "late and non-proxy requests never appear in the selected router's stream", %{
    conn: conn,
    user: user
  } do
    {router, _} = router_fixture(user)
    {other, _} = router_fixture(user)
    {:ok, view, _} = live(conn, ~p"/logs?router_id=#{router.id}")

    pending =
      PendingLog.build(
        router,
        Ecto.UUID.generate(),
        %{provider: "test_provider", model: "test-model"},
        false
      )

    for attrs <- [
          %{router_id: other.id},
          %{traffic_type: "evaluation_judge"},
          %{traffic_type: "playground"}
        ] do
      send(view.pid, {:log_pending, Map.merge(pending, attrs)})
      refute has_element?(view, "#logs-#{pending.request_id}")
    end

    old_router = log_fixture(other)
    send(view.pid, {:log_created, old_router})
    log_fixture(router, %{traffic_type: "evaluation_candidate"})
    log_fixture(router, %{traffic_type: "playground"})
    assert has_element?(view, "#logs-count", "0 requests")
  end

  test "live completions have one persisted identity and the same 100 row cap as refresh", %{
    conn: conn,
    user: user
  } do
    {router, _} = router_fixture(user)
    first = log_fixture(router)
    for _ <- 1..99, do: log_fixture(router)
    {:ok, view, _} = live(conn, ~p"/logs?router_id=#{router.id}")
    latest = log_fixture(router)
    send(view.pid, {:log_created, latest})
    assert has_element?(view, "#logs-#{latest.id}")
    refute has_element?(view, "#logs-#{first.id}")
    assert has_element?(view, "#logs-count", "showing 100 of 101 requests")
    send(view.pid, {:log_created, first})
    assert has_element?(view, "#logs-count", "showing 100 of 101 requests")
  end

  test "in-flight playground and evaluation calls stay hidden when opening Logs", %{
    conn: conn,
    user: user
  } do
    {router, _} = router_fixture(user)
    step = %{provider: "test_provider", model: "test-model"}

    for traffic <- ["playground", "evaluation_candidate", "proxy"] do
      pending = PendingLog.build(router, Ecto.UUID.generate(), step, false, traffic)
      DodoRouter.Activity.request_started(router.id, pending.request_id, pending)
    end

    # The call follows all three casts from this process, before LiveView mounts.
    pending = DodoRouter.Activity.list_pending([router.id])
    {:ok, view, _} = live(conn, ~p"/logs?router_id=#{router.id}")
    {:ok, favorites, _} = live(conn, ~p"/logs?favorites=true")

    for row <- pending do
      assert has_element?(view, "#logs-#{row.request_id}") == (row.traffic_type == "proxy")
      refute has_element?(favorites, "#logs-#{row.request_id}")
      DodoRouter.Activity.request_completed(router.id, row.request_id)
    end
  end

  test "changing the router keeps the window, status and favorites in the URL", %{
    conn: conn,
    user: user
  } do
    {router, _} = router_fixture(user)
    {:ok, view, _} = live(conn, ~p"/logs?status=error&range=7d&favorites=true")
    view |> form("#logs-filters", filters: %{router_id: router.id}) |> render_change()
    path = ~p"/logs?router_id=#{router.id}&range=7d&status=error&favorites=true"
    assert_patch(view, path)
    {:ok, again, _} = live(conn, path)
    assert has_element?(again, "#filters_status option[value='error'][selected]")
    assert has_element?(again, "#filters_range option[value='7d'][selected]")
    assert has_element?(again, "#filters_favorites[checked]")

    render_change(again, :select_router, %{"router_id" => ""})
    assert_patch(again, ~p"/logs?range=7d&status=error&favorites=true")
  end

  test "the failures breakdown measures the visible window and favorite filter", %{
    conn: conn,
    user: user
  } do
    {router, _} = router_fixture(user)
    attrs = %{status: "error", final_model: "selected-model", favorite: true}
    log_fixture(router, attrs)
    log_fixture(router, %{status: "error", final_model: "not-favorited"})

    log_fixture(router, %{attrs | final_model: "old-model"})
    |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -4, :day))
    |> DodoRouter.Repo.update!()

    path = ~p"/logs?router_id=#{router.id}&failures=true&favorites=true"
    {:ok, view, _} = live(conn, path)
    assert has_element?(view, "#filters_range option[value='24h'][selected]")
    assert has_element?(view, "#failure-breakdown", "selected-model")
    refute has_element?(view, "#failure-breakdown", "not-favorited")
    refute has_element?(view, "#failure-breakdown", "old-model")

    view |> form("#logs-filters", filters: %{range: ""}) |> render_change()
    assert has_element?(view, "#filters_range option[value=''][selected]")
    assert has_element?(view, "#failure-breakdown", "old-model")
    log_fixture(router, %{attrs | final_model: "fresh-failure"})
    assert has_element?(view, "#failure-breakdown", "fresh-failure")
  end
end
