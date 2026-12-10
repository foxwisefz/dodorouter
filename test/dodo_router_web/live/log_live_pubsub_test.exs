defmodule DodoRouterWeb.LogLivePubSubTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias DodoRouter.RoutersFixtures
  alias DodoRouter.Logs

  setup :register_and_log_in_user

  describe "live updates" do
    test "an abandoned Gemini turn disappears from Logs and the router overview", %{
      conn: conn,
      user: user
    } do
      {router, _} = RoutersFixtures.router_fixture(user)
      id = Ecto.UUID.generate()

      pending =
        router
        |> DodoRouter.Logs.PendingLog.build(id, %{provider: "google", model: "gemini-live"}, true)
        |> Map.put(:call_type, "realtime")

      DodoRouter.Activity.request_started(router.id, id, pending)
      assert [_] = DodoRouter.Activity.list_pending([router.id])
      {:ok, logs, _} = live(conn, ~p"/logs")
      {:ok, overview, _} = live(conn, ~p"/routers/#{router.id}")
      assert has_element?(logs, "#logs-#{id}", "gemini-live")
      assert has_element?(overview, "#recent_logs-#{id}", "gemini-live")

      DodoRouter.Activity.request_completed(router.id, id)

      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        "router:#{router.id}:logs",
        {:log_pending_removed, %{router_id: router.id, request_id: id}}
      )

      refute has_element?(logs, "#logs-#{id}")
      refute has_element?(logs, "#logs-in-flight")
      refute has_element?(overview, "#recent_logs-#{id}")
      assert has_element?(overview, "#recent-logs-card", "Requests will appear here")
    end

    test "receives new log via PubSub", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, live, _html} = live(conn, ~p"/logs?router_id=#{router.id}")

      # Create a log - this broadcasts to subscribers
      {:ok, _log} =
        Logs.create_log(%{
          router_id: router.id,
          request_id: Ecto.UUID.generate(),
          status: "success",
          final_provider: "live-test-provider",
          final_model: "test-model"
        })

      # LiveView should receive the broadcast and update
      assert render(live) =~ "live-test-provider"
    end

    test "a pending row moves to the backup step when a fallback fires", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, live, _html} = live(conn, ~p"/logs?router_id=#{router.id}")

      request_id = Ecto.UUID.generate()

      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        "router:#{router.id}:logs",
        {:log_pending,
         %{
           request_id: request_id,
           router_id: router.id,
           status: "pending",
           inserted_at: DateTime.utc_now(),
           final_provider: "anthropic",
           final_model: "claude-opus-4-8",
           latency_ms: nil,
           total_tokens: nil,
           attempted_steps: [%{"provider" => "anthropic", "model" => "claude-opus-4-8"}]
         }}
      )

      assert render(live) =~ "claude-opus-4-8"

      # FallbackChain broadcasts this when it starts a step past the first —
      # the row must show the backup actually serving, not the dead provider.
      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        "router:#{router.id}:logs",
        {:log_pending_update,
         %{
           router_id: router.id,
           request_id: request_id,
           provider: "moonshot",
           model: "kimi-k2.6",
           plan_type: "coding",
           step_index: 1,
           timestamp: DateTime.utc_now()
         }}
      )

      html = render(live)
      # The hop chain shows both providers, and the model line names the
      # backup now serving instead of the provider that died.
      assert html =~ "moonshot"
      assert html =~ "anthropic"
      assert html =~ "kimi-k2.6"
      refute html =~ "claude-opus-4-8"
    end

    test "shows pending log then completed log", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)

      {:ok, live, _html} = live(conn, ~p"/logs?router_id=#{router.id}")

      request_id = Ecto.UUID.generate()

      # Send pending notification with required fields
      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        "router:#{router.id}:logs",
        {:log_pending,
         %{
           request_id: request_id,
           router_id: router.id,
           status: "pending",
           inserted_at: DateTime.utc_now(),
           final_provider: nil,
           final_model: nil,
           latency_ms: nil,
           total_tokens: nil,
           attempted_steps: []
         }}
      )

      html = render(live)
      assert html =~ "pending"
      assert has_element?(live, "#logs-count", "0 completed requests")
      assert has_element?(live, "#logs-in-flight", "1 in flight")

      # Now send completed log
      {:ok, _log} =
        Logs.create_log(%{
          router_id: router.id,
          request_id: request_id,
          status: "success",
          final_provider: "completed-provider",
          final_model: "test-model"
        })

      html = render(live)
      assert html =~ "success"
      assert html =~ "completed-provider"
      assert has_element?(live, "#logs-count", "1 request")
      refute has_element?(live, "#logs-in-flight")
    end
  end

  describe "in-flight requests at mount" do
    test "a request started before mount appears as a pending row and still tracks fallbacks", %{
      conn: conn,
      user: user
    } do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      request_id = Ecto.UUID.generate()

      pending =
        DodoRouter.Logs.PendingLog.build(
          router,
          request_id,
          %{provider: "anthropic", model: "claude-opus-4-8"},
          false
        )

      DodoRouter.Activity.request_started(router.id, request_id, pending)
      wait_until(fn -> DodoRouter.Activity.list_pending([router.id]) != [] end)

      # Router-filtered view: the pending row must come from Activity, since
      # the :log_pending broadcast fired before this LiveView existed.
      {:ok, live, html} = live(conn, ~p"/logs?router_id=#{router.id}")
      assert has_element?(live, "#logs-#{request_id}")
      assert html =~ "claude-opus-4-8"

      # The merged row must be tracked in pending_by_request so a fallback
      # firing after mount still moves it to the backup step.
      Phoenix.PubSub.broadcast(
        DodoRouter.PubSub,
        "router:#{router.id}:logs",
        {:log_pending_update,
         %{
           router_id: router.id,
           request_id: request_id,
           provider: "moonshot",
           model: "kimi-k2.6",
           plan_type: "coding",
           step_index: 1,
           timestamp: DateTime.utc_now()
         }}
      )

      assert render(live) =~ "kimi-k2.6"

      # All-routers view sees it too.
      {:ok, live_all, _html} = live(conn, ~p"/logs")
      assert has_element?(live_all, "#logs-#{request_id}")

      DodoRouter.Activity.request_completed(router.id, request_id)
    end

    test "the failures view does not show in-flight requests", %{conn: conn, user: user} do
      {router, _api_key} = RoutersFixtures.router_fixture(user)
      request_id = Ecto.UUID.generate()

      pending =
        DodoRouter.Logs.PendingLog.build(
          router,
          request_id,
          %{provider: "anthropic", model: "claude-opus-4-8"},
          false
        )

      DodoRouter.Activity.request_started(router.id, request_id, pending)
      wait_until(fn -> DodoRouter.Activity.list_pending([router.id]) != [] end)

      {:ok, live, _html} = live(conn, ~p"/logs?router_id=#{router.id}&failures=true")
      refute has_element?(live, "#logs-#{request_id}")

      DodoRouter.Activity.request_completed(router.id, request_id)
    end
  end

  defp wait_until(fun, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    cond do
      fun.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        flunk("condition not met within timeout")

      true ->
        Process.sleep(20)
        wait_until(fun, deadline - System.monotonic_time(:millisecond))
    end
  end
end
