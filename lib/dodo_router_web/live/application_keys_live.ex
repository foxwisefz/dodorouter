defmodule DodoRouterWeb.ApplicationKeysLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Applications.Keys}

  @impl true
  def mount(%{"id" => id}, _, socket) do
    case Applications.get(socket.assigns.current_scope, id) do
      nil ->
        {:ok, redirect(socket, to: ~p"/applications")}

      app ->
        {:ok,
         socket
         |> assign(
           page_title: "Application keys · " <> app.name,
           app: app,
           token: nil,
           form: to_form(%{}, as: :key)
         )
         |> stream(:keys, Keys.list(socket.assigns.current_scope, id))}
    end
  end

  @impl true
  def handle_event("issue", %{"key" => params}, socket) do
    %{current_scope: scope, app: app} = socket.assigns

    routes =
      case params["routes"] do
        ["all"] -> :all
        ids -> ids
      end

    case Keys.issue(scope, app.id, params["name"], routes) do
      {:ok, key, token} ->
        {:noreply,
         socket |> clear_flash() |> assign(token: token) |> stream_insert(:keys, key, at: 0)}

      :error ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Name the key and choose either all routes or specific routes."
         )}
    end
  end

  def handle_event("dismiss", _, socket), do: {:noreply, assign(socket, :token, nil)}

  def handle_event("revoke", %{"id" => id}, socket) do
    %{current_scope: scope, app: app} = socket.assigns

    case Keys.revoke(scope, app.id, id) do
      :ok ->
        {:noreply,
         socket |> assign(token: nil) |> stream(:keys, Keys.list(scope, app.id), reset: true)}

      :error ->
        {:noreply, put_flash(socket, :error, "This key is unavailable.")}
    end
  end

  defp access(%{all_routes: true}, _), do: "All current and future routes"

  defp access(key, routers) do
    names = Map.new(routers, &{&1.id, &1.slug})
    Enum.map_join(key.route_ids, ", ", &Map.get(names, &1, "Removed route"))
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-3xl mx-auto space-y-6 py-6">
        <div>
          <.link navigate={~p"/applications/#{@app.id}/routing"} class="text-sm link link-primary">
            {@app.name} / Routing
          </.link>
          <h1 class="font-semibold text-3xl tracking-tight mt-2">Application keys</h1>
          <p class="text-sm text-base-content/70 mt-2">
            Send your key as a bearer token. Select a permitted route with <code>X-Dodo-Route</code>
            on each request.
          </p>
          <code class="block text-sm mt-3 break-all">
            {DodoRouterWeb.Endpoint.url()}/a/{@app.id}/v1
          </code>
        </div>
        <div :if={@token} class="rounded-2xl p-5 bg-success/10 space-y-3">
          <p class="font-semibold">Save this key now. It’s only shown once.</p>
          <code class="block break-all select-all">{@token}</code>
          <button
            id="copy-app-key"
            phx-hook="CopyButton"
            data-copy={@token}
            class="btn btn-sm btn-primary"
          >
            <.icon name="hero-clipboard" class="size-4" /> Copy key
          </button>
          <button id="dismiss-key" phx-click="dismiss" class="btn btn-sm btn-ghost">Done</button>
        </div>
        <.form
          :if={!@token}
          for={@form}
          id="issue-app-key"
          phx-submit="issue"
          class="bg-base-100 border border-base-300 rounded-2xl p-5 space-y-4"
        >
          <.input
            field={@form[:name]}
            label="Key name"
            required
            maxlength="80"
            placeholder="Production backend"
          />
          <fieldset>
            <legend class="text-sm font-medium mb-2">Route access</legend>
            <label
              :for={
                {name, id} <- [
                  {"All current and future routes", "all"} | Enum.map(@app.routers, &{&1.slug, &1.id})
                ]
              }
              class="flex gap-2 items-center py-1.5 text-sm cursor-pointer"
            >
              <input
                type="checkbox"
                id={"allow-#{id}"}
                class="checkbox checkbox-sm"
                name="key[routes][]"
                value={id}
              />{name}
            </label>
          </fieldset>
          <button id="create-app-key" class="btn btn-primary" phx-disable-with="Creating…">
            Create key
          </button>
        </.form>
        <section>
          <h2 class="text-lg font-semibold mb-2">Active keys</h2>
          <div id="application-keys" phx-update="stream" class="divide-y divide-base-300">
            <p id="no-application-keys" class="hidden only:block text-sm text-base-content/60">
              No application keys yet.
            </p>
            <div :for={{id, key} <- @streams.keys} id={id} class="flex items-center gap-4 py-4">
              <div class="flex-1 min-w-0 break-words">
                <p class="font-medium">{key.name}</p>
                <code class="text-xs text-base-content/60">{key.prefix}…</code>
                <p class="text-sm mt-1">{access(key, @app.routers)}</p>
              </div>
              <button
                id={"revoke-key-#{key.id}"}
                class="btn btn-ghost btn-sm text-error"
                phx-click="revoke"
                phx-value-id={key.id}
                data-confirm={"Revoke #{key.name}? New requests using this key will fail immediately."}
              >
                Revoke
              </button>
            </div>
          </div>
        </section>
      </div>
    </Layouts.app>
    """
  end
end
