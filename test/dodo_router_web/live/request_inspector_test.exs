defmodule DodoRouterWeb.RequestInspectorTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{Applications, LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  setup %{user: user, scope: scope} do
    {router, _} = RoutersFixtures.router_fixture(user)
    {:ok, app} = Applications.save(scope, nil, "Walkbot", [router.id])

    log =
      LogsFixtures.log_with_session(router, "lesson", %{
        attempted_steps: [%{"status" => "success", "detail" => "sensitive attempt detail"}]
      })

    %{app: app, log: log}
  end

  test "the player gets only attempt counts, restricted to the application's routes", c do
    {other, _} = RoutersFixtures.router_fixture(c.user)
    LogsFixtures.log_with_session(other, "lesson", %{attempted_steps: [%{}]})
    {:ok, view, html} = live(c.conn, ~p"/sessions/lesson/timeline?application_id=#{c.app.id}")

    [attempts] =
      view
      |> element("#conversation-player")
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#conversation-player")
      |> LazyHTML.attribute("data-attempts")

    assert Jason.decode!(attempts) == %{c.log.id => 1}
    refute html =~ "sensitive attempt detail"
  end

  test "request back link and session link both return to the focused request", c do
    origin =
      ~p"/sessions/lesson/timeline?application_id=#{c.app.id}&request_id=#{c.log.id}" <>
        "#conversation-player"

    {:ok, view, _} =
      live(c.conn, ~p"/logs/#{c.log.id}?application_id=#{c.app.id}&return_to=#{origin}")

    assert has_element?(view, "#log-back-link[href='#{origin}']")
    assert has_element?(view, "#log-session-link[href='#{origin}']")
  end

  test "invalid or external destinations are discarded", c do
    for origin <- [
          "//example.com",
          "https://example.com",
          "/\\example.com",
          "/\t/example.com",
          "/%2fexample.com"
        ] do
      {:ok, view, _} = live(c.conn, ~p"/logs/#{c.log.id}?return_to=#{origin}")
      assert has_element?(view, "#log-back-link[href='/logs']")
    end
  end
end
