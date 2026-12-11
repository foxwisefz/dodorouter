defmodule DodoRouterWeb.RouterSetupLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import DodoRouter.LogsFixtures
  import DodoRouter.ProvidersFixtures
  import DodoRouter.RoutersFixtures

  alias DodoRouter.Logs.PendingLog
  alias DodoRouter.Routers

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _key} = router_fixture(user)
    %{router: router}
  end

  test "offers one next action and targets the first step that needs a key", %{
    user: user,
    router: router,
    conn: conn
  } do
    {:ok, view, _} = live(conn, ~p"/routers/#{router}")
    assert has_element?(view, "#setup-provider[aria-current='step']")

    {:ok, providers, _} =
      view |> element("#setup-action") |> render_click() |> follow_redirect(conn)

    assert has_element?(providers, "#return-to-router a[href='/routers/#{router.id}']")
    key = provider_key_fixture(user, %{"provider_slug" => "zai_standard"})

    {:ok, view, _} =
      providers |> element("#return-to-router a") |> render_click() |> follow_redirect(conn)

    assert has_element?(view, "#setup-action[href='/routers/#{router.id}/routing']")

    first = add_step(router)
    {:ok, _} = Routers.update_routing_step(first, %{provider_key_id: key.id})
    second = add_step(router)

    {:ok, view, _} = live(conn, ~p"/routers/#{router}")
    assert has_element?(view, "#setup-action[href='#step-key-#{second.id}']")
    assert has_element?(view, "select#step-key-#{second.id}")

    view
    |> form("#step-key-form-#{second.id}", key_id: key.id)
    |> render_change()

    view |> element("#apply-routing") |> render_click()

    assert has_element?(view, "#setup-action[href='#connect']")
    assert has_element?(view, "#setup-request[aria-current='step']")

    view |> element("#connect button[phx-click='toggle_connect']") |> render_click()
    refute has_element?(view, "#copy-snippet")

    view |> element("#setup-action") |> render_click()
    assert has_element?(view, "#copy-snippet")

    view |> element("#setup-action") |> render_click()
    assert has_element?(view, "#copy-snippet")
  end

  test "an unassigned step offers a provider key the user can actually add", %{
    user: user,
    router: router,
    conn: conn
  } do
    provider_key_fixture(user, %{"provider_slug" => "anthropic"})
    add_step(router)

    {:ok, view, _} = live(conn, ~p"/routers/#{router}")
    assert has_element?(view, "#setup-assignment[aria-current='step']")

    {:ok, providers, _} =
      view |> element("#setup-action") |> render_click() |> follow_redirect(conn)

    assert has_element?(
             providers,
             "button[phx-click='start_add'][phx-value-provider='zai_standard']"
           )

    refute has_element?(
             providers,
             "button[phx-click='start_add'][phx-value-provider='zai_coding']"
           )

    assert has_element?(providers, "#return-to-router a[href='/routers/#{router.id}']")
  end

  test "editing the plan updates the setup action on the same page", %{
    user: user,
    router: router,
    conn: conn
  } do
    provider_key_fixture(user, %{"provider_slug" => "anthropic"})
    step = add_step(router)

    {:ok, _} =
      DodoRouter.Models.upsert_model(%{
        provider_slug: "zai",
        model_id: "glm-5",
        display_name: "GLM",
        last_seen_at: DateTime.utc_now()
      })

    {:ok, view, _} = live(conn, ~p"/routers/#{router}/routing/#{step}/edit")

    view |> form("#routing-modal form", step: %{key_slug: "zai_coding"}) |> render_change()
    view |> form("#routing-modal form", step: %{model: "glm-5"}) |> render_submit()
    assert_patch(view, ~p"/routers/#{router}")
    view |> element("#apply-routing") |> render_click()

    {:ok, providers, _} =
      view |> element("#setup-action") |> render_click() |> follow_redirect(conn)

    assert has_element?(
             providers,
             "button[phx-click='start_add'][phx-value-provider='zai_coding']"
           )

    refute has_element?(
             providers,
             "button[phx-click='start_add'][phx-value-provider='zai_standard']"
           )
  end

  test "changing an assigned step to a provider without keys reopens key setup", %{
    user: user,
    router: router,
    conn: conn
  } do
    key = provider_key_fixture(user, %{"provider_slug" => "zai_standard"})
    {:ok, step} = Routers.update_routing_step(add_step(router), %{provider_key_id: key.id})

    {:ok, _} =
      DodoRouter.Models.upsert_model(%{
        provider_slug: "openai",
        model_id: "router-test",
        display_name: "Test",
        last_seen_at: DateTime.utc_now()
      })

    {:ok, view, _} = live(conn, ~p"/routers/#{router}/routing/#{step}/edit")

    view |> form("#routing-modal form", step: %{key_slug: "openai"}) |> render_change()
    view |> form("#routing-modal form", step: %{model: "router-test"}) |> render_submit()
    assert_patch(view, ~p"/routers/#{router}")
    view |> element("#apply-routing") |> render_click()

    assert %{provider: "openai", provider_key_id: nil} =
             Routers.get_routing_step!(router, step.id)

    assert has_element?(view, "#setup-assignment[aria-current='step']")
  end

  test "only a successful client request finishes setup on the open page and on reload", %{
    user: user,
    router: router,
    conn: conn
  } do
    key = provider_key_fixture(user, %{"provider_slug" => "zai_standard"})
    {:ok, _} = Routers.update_routing_step(add_step(router), %{provider_key_id: key.id})
    {:ok, view, _} = live(conn, ~p"/routers/#{router}")

    pending =
      PendingLog.build(router, Ecto.UUID.generate(), %{provider: "zai", model: "glm-5"}, false)

    send(view.pid, {:log_pending, pending})
    assert has_element?(view, "#setup-checklist")

    for attrs <- [
          %{status: "error", http_status: 502},
          %{traffic_type: "evaluation_candidate"},
          %{traffic_type: "playground"}
        ] do
      log_fixture(router, attrs)
      assert has_element?(view, "#setup-checklist")
    end

    {:ok, reloaded, _} = live(conn, ~p"/routers/#{router}")
    assert has_element?(reloaded, "#setup-checklist")

    original = log_fixture(router, %{status: "error", http_status: 502})
    log_fixture(router, %{replayed_from_id: original.id})
    assert has_element?(reloaded, "#setup-checklist")

    served = log_fixture(router, %{status: "fallback"})
    refute has_element?(reloaded, "#setup-checklist")

    served
    |> Ecto.Changeset.change(inserted_at: DateTime.add(served.inserted_at, -2, :day))
    |> DodoRouter.Repo.update!()

    for _ <- 1..11, do: log_fixture(router, %{status: "error", http_status: 502})
    {:ok, reloaded, _} = live(conn, ~p"/routers/#{router}")
    refute has_element?(reloaded, "#setup-checklist")
  end

  defp add_step(router) do
    {:ok, step} = Routers.create_routing_step(router, %{provider: "zai", model: "glm-5"})
    step
  end

  for {provider, plan, available_slug, needed_slug} <- [
        {"zai", "coding", "zai_standard", "zai_coding"},
        {"moonshot", "standard", "moonshot_coding", "moonshot"}
      ] do
    test "#{provider} #{plan} requires a key for that plan", %{
      user: user,
      router: router,
      conn: conn
    } do
      key = provider_key_fixture(user, %{"provider_slug" => unquote(available_slug)})

      {:ok, step} =
        Routers.create_routing_step(router, %{
          provider: unquote(provider),
          model: "test-model",
          plan_type: unquote(plan)
        })

      {:ok, view, _} = live(conn, ~p"/routers/#{router}")

      refute has_element?(view, "#step-key-#{step.id} option[value='#{key.id}']")
      # A selection made before the step's plan changed must be rejected on submit.
      render_change(view, :assign_key, %{"step_id" => step.id, "key_id" => key.id})
      assert is_nil(Routers.get_routing_step!(router, step.id).provider_key_id)

      {:ok, _} = Routers.update_routing_step(step, %{provider_key_id: key.id})
      {:ok, view, _} = live(conn, ~p"/routers/#{router}")
      assert has_element?(view, "#setup-assignment[aria-current='step']")

      {:ok, providers, _} =
        view |> element("#setup-action") |> render_click() |> follow_redirect(conn)

      assert has_element?(
               providers,
               "button[phx-click='start_add'][phx-value-provider='#{unquote(needed_slug)}']"
             )

      replacement = provider_key_fixture(user, %{"provider_slug" => unquote(needed_slug)})

      {:ok, view, _} =
        providers |> element("#return-to-router a") |> render_click() |> follow_redirect(conn)

      assert has_element?(view, "#setup-action[href='#step-key-#{step.id}']")
      view |> form("#step-key-form-#{step.id}", key_id: replacement.id) |> render_change()
      view |> element("#apply-routing") |> render_click()

      assert has_element?(
               view,
               "#step-key-#{step.id} option[value='#{replacement.id}'][selected]"
             )

      assert has_element?(view, "#setup-request[aria-current='step']")
    end
  end

  test "standard Anthropic steps accept both subscription and API keys", %{
    user: user,
    router: router,
    conn: conn
  } do
    api = provider_key_fixture(user, %{"provider_slug" => "anthropic"})
    oauth = provider_key_fixture(user, %{"provider_slug" => "anthropic_oauth"})

    {:ok, step} =
      Routers.create_routing_step(router, %{
        provider: "anthropic",
        model: "test-model",
        provider_key_id: oauth.id
      })

    {:ok, view, _} = live(conn, ~p"/routers/#{router}")
    assert has_element?(view, "#step-key-#{step.id} option[value='#{oauth.id}'][selected]")
    view |> form("#step-key-form-#{step.id}", key_id: api.id) |> render_change()
    view |> element("#apply-routing") |> render_click()
    assert has_element?(view, "#step-key-#{step.id} option[value='#{api.id}'][selected]")
    assert has_element?(view, "#setup-request[aria-current='step']")
  end
end
