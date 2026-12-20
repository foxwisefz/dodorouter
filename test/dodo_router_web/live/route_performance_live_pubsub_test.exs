defmodule DodoRouterWeb.RoutePerformanceLivePubSubTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias DodoRouter.{LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  defp home_id(user) do
    [app] = DodoRouter.Applications.ensure_home(DodoRouter.Accounts.Scope.for_user(user))
    app.id
  end

  describe "live updates" do
    test "a quiet dashboard shows its first completed request on refresh", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      {:ok, view, _} = live(conn, ~p"/applications/#{home_id(user)}/costs/details")
      assert has_element?(view, "#request-outcomes-empty")

      failed = LogsFixtures.log_fixture(router, %{status: "error"})
      send(view.pid, :refresh)

      assert has_element?(view, "#delivery-rate", "0%")
      assert has_element?(view, "#kpi-requests", "0 of 1 request delivered")
      assert has_element?(view, "#recent-request-#{failed.id}")
      refute has_element?(view, "#request-outcomes-empty")
    end
  end
end
