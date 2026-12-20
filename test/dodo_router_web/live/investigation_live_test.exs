defmodule DodoRouterWeb.InvestigationLiveTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  alias DodoRouter.{Accounts.Scope, Applications, LogsFixtures, RoutersFixtures}
  setup :register_and_log_in_user

  setup c do
    {r, _} = RoutersFixtures.router_fixture(c.user)
    {:ok, a} = Applications.save(Scope.for_user(c.user), nil, "Walkbot", [r.id])
    %{route: r, path: "/applications/#{a.id}", app: a}
  end

  test "production activity leads to a fixed incident and the exact request", c do
    err = LogsFixtures.log_with_session(c.route, "Story42", %{status: "error", http_status: 429})
    recovered = LogsFixtures.log_fixture(c.route, %{status: "fallback"})
    LogsFixtures.log_fixture(c.route, %{status: "error", traffic_type: "playground"})
    LogsFixtures.log_fixture(c.route)
    {:ok, v, _} = live(c.conn, c.path)
    assert has_element?(v, "#production-health", "2 of 3 succeeded")
    assert has_element?(v, "#production-health", "1 recovered")
    assert has_element?(v, "#traffic-hours a[href*='from='][href*='to=']")
    v |> element("#recent-incidents a") |> render_click()
    assert has_element?(v, "#investigation", "1 failed")

    assert has_element?(
             v,
             "#affected-#{err.id} a[href*='/sessions/Story42/timeline'][href*='request_id=#{err.id}'][href*='application_id=#{c.app.id}']"
           )

    assert has_element?(
             v,
             "#affected-#{recovered.id} a[href*='/logs/#{recovered.id}'][href*='return_to=']"
           )

    refute has_element?(v, "#affected-#{recovered.id} a[href*='/timeline']")
    v |> element("#close-investigation") |> render_click()
    assert has_element?(v, "#production-health")
  end

  test "hourly bins exclude unrelated routes and separate previous-day activity", c do
    {other, _} = RoutersFixtures.router_fixture(c.user)
    LogsFixtures.log_fixture(other)

    for hour <- [1, 3, 3, 25] do
      LogsFixtures.log_fixture(c.route)
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -hour, :hour))
      |> DodoRouter.Repo.update!()
    end

    {:ok, v, _} = live(c.conn, c.path)
    assert has_element?(v, "#production-health", "3 of 3 succeeded")
    assert has_element?(v, "#production-health", "1 request in the previous 24 hours")
    assert has_element?(v, "#traffic-hours a[title*='2 requests']")
    assert Enum.count(LazyHTML.query(LazyHTML.from_fragment(render(v)), "#traffic-hours a")) == 2
  end

  test "incident pages preserve the pinned interval and hide missing codes", c do
    for _ <- 1..21, do: LogsFixtures.log_fixture(c.route, %{status: "fallback"})
    {:ok, v, _} = live(c.conn, c.path)
    refute has_element?(v, "#recent-incidents", "HTTP")
    v |> element("#recent-incidents a") |> render_click()
    v |> element("#investigation a", "Older") |> render_click()
    assert has_element?(v, "#investigation", "Page 2")

    assert Enum.count(
             LazyHTML.query(LazyHTML.from_fragment(render(v)), "#affected-requests > div")
           ) ==
             1

    v |> element("#investigation a", "Newer") |> render_click()
    assert has_element?(v, "#investigation", "Page 1")
  end

  test "empty production traffic never implies success", c do
    {:ok, v, _} = live(c.conn, c.path)
    assert has_element?(v, "#production-health", "No production requests")
    refute has_element?(v, "#recent-incidents")
  end
end
