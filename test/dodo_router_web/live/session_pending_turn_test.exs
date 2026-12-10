defmodule DodoRouterWeb.SessionPendingTurnTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{Activity, LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  test "an active first turn survives reload, then gives way to its completed log", %{
    user: user,
    conn: conn
  } do
    {router, _} = RoutersFixtures.router_fixture(user)
    {other_router, _} = RoutersFixtures.router_fixture(user)
    path = ~p"/routers/#{router.id}/sessions/voice"
    {:ok, view, _} = live(conn, path)
    pending = start_turn(router, "voice")
    other = start_turn(router, "elsewhere")
    foreign = start_turn(other_router, "voice")
    assert has_element?(view, "#voice-session #in-flight-#{pending.request_id}", "In flight")
    refute has_element?(view, "#in-flight-#{other.request_id}")
    refute has_element?(view, "#in-flight-#{foreign.request_id}")
    refute has_element?(view, "#in-flight-#{pending.request_id} a")
    {:ok, reopened, _} = live(conn, path)
    assert has_element?(reopened, "#in-flight-#{pending.request_id}")
    refute has_element?(reopened, "#in-flight-#{other.request_id}")
    refute has_element?(reopened, "#in-flight-#{foreign.request_id}")
    refute has_element?(reopened, "button[phx-click=edit_name]")
    assert has_element?(reopened, ".voice-turn-count", "0 completed turns")

    log =
      LogsFixtures.log_with_session(router, "voice", %{
        request_id: pending.request_id,
        final_provider: "google",
        call_type: "realtime"
      })

    refute has_element?(reopened, "#in-flight-#{pending.request_id}")
    assert has_element?(reopened, "#turn-#{log.id} h3", "Turn 1")
  end

  test "abandoning one turn only clears its own row", %{user: user, conn: conn} do
    {router, _} = RoutersFixtures.router_fixture(user)
    first = start_turn(router, "voice")
    second = start_turn(router, "voice")
    {:ok, view, _} = live(conn, ~p"/routers/#{router.id}/sessions/voice")
    assert has_element?(view, "#in-flight-#{first.request_id}")
    assert has_element?(view, "#in-flight-#{second.request_id}")
    Activity.request_completed(router.id, first.request_id)

    Phoenix.PubSub.broadcast(
      DodoRouter.PubSub,
      "router:#{router.id}:logs",
      {:log_pending_removed, first}
    )

    refute has_element?(view, "#in-flight-#{first.request_id}")
    assert has_element?(view, "#in-flight-#{second.request_id}")
  end

  defp start_turn(router, session) do
    log = %{
      request_id: Ecto.UUID.generate(),
      router_id: router.id,
      session_id: session,
      call_type: "realtime",
      final_provider: "google",
      final_model: "gemini-live",
      status: "pending",
      inserted_at: DateTime.utc_now()
    }

    Activity.request_started(router.id, log.request_id, log)
    Phoenix.PubSub.broadcast(DodoRouter.PubSub, "router:#{router.id}:logs", {:log_pending, log})
    log
  end
end
