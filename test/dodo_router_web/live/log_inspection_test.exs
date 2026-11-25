defmodule DodoRouterWeb.LogInspectionTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  test "completed rows link to the relevant detail tab and keep the filtered list as their return destination",
       %{user: user, conn: conn} do
    {router, _key} = RoutersFixtures.router_fixture(user)

    logs =
      for status <- ~w(success error fallback),
          do: LogsFixtures.log_fixture(router, %{status: status})

    list_path = ~p"/logs?router_id=#{router.id}"
    {:ok, view, _html} = live(conn, list_path)

    for log <- logs do
      link = "#logs-#{log.id}-open"
      assert has_element?(view, "a#{link}")

      [href] =
        view
        |> element(link)
        |> render()
        |> LazyHTML.from_fragment()
        |> LazyHTML.query("a")
        |> LazyHTML.attribute("href")

      uri = URI.parse(href)
      assert uri.path == ~p"/logs/#{log.id}"
      params = URI.decode_query(uri.query)
      assert params["return_to"] == list_path
      assert params["tab"] == if(log.status in ["error", "fallback"], do: "trace")
      assert has_element?(view, "#logs-#{log.id}", String.slice(log.request_id, 0, 8))
    end
  end

  test "saving a request updates the same list without opening the detail view", %{
    user: user,
    conn: conn
  } do
    {router, _key} = RoutersFixtures.router_fixture(user)
    log = LogsFixtures.log_fixture(router)
    {:ok, view, _html} = live(conn, ~p"/logs")
    id = "#logs-#{log.id}-favorite"
    assert has_element?(view, "button#{id}[aria-pressed=false]")
    view |> element(id) |> render_click()
    assert has_element?(view, "button#{id}[aria-pressed=true]")
  end

  test "the filtered empty state links back to all requests", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/logs?favorites=true")
    assert has_element?(view, "#logs-empty a[href='/logs']", "Clear filters")
  end
end
