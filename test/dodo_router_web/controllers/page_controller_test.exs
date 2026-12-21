defmodule DodoRouterWeb.PageControllerTest do
  use DodoRouterWeb.ConnCase

  test "GET / creates exactly one application for a new account", %{conn: conn} do
    user = DodoRouter.AccountsFixtures.user_fixture()
    conn = log_in_user(conn, user)
    first = get(conn, ~p"/")
    second = get(conn, ~p"/")
    [app] = DodoRouter.Applications.list(DodoRouter.Accounts.Scope.for_user(user))
    assert redirected_to(first) == ~p"/applications/#{app.id}"
    assert redirected_to(second) == redirected_to(first)
  end

  test "GET / groups existing routes into a first application", %{conn: conn} do
    user = DodoRouter.AccountsFixtures.user_fixture()
    {router, _key} = DodoRouter.RoutersFixtures.router_fixture(user)
    conn = conn |> log_in_user(user) |> get(~p"/")
    scope = DodoRouter.Accounts.Scope.for_user(user)
    [app] = DodoRouter.Applications.list(scope)
    assert redirected_to(conn) == ~p"/applications/#{app.id}"
    assert [saved] = DodoRouter.Applications.get(scope, app.id).routers
    assert saved.id == router.id
  end

  test "GET / sends visitors to the login page without an error flash", %{conn: conn} do
    conn = get(conn, ~p"/")

    # A first visit to the app root is not a mistake — no scary red flash.
    assert redirected_to(conn) == ~p"/users/log-in"
    refute Phoenix.Flash.get(conn.assigns.flash, :error)
  end
end
