defmodule DodoRouterWeb.PageController do
  use DodoRouterWeb, :controller

  def home(conn, _params) do
    if scope = conn.assigns[:current_scope] do
      case DodoRouter.Applications.ensure_home(scope) do
        [%{id: id}] ->
          redirect(conn, to: ~p"/applications/#{id}")

        [_ | _] ->
          redirect(conn, to: ~p"/applications")
      end
    else
      # Send visitors straight to login without the "you must log in"
      # error flash they'd get from bouncing off an authenticated route.
      redirect(conn, to: ~p"/users/log-in")
    end
  end
end
