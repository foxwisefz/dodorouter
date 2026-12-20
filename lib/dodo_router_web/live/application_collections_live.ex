defmodule DodoRouterWeb.ApplicationCollectionsLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Applications.Collections}

  @impl true
  def mount(%{"id" => id}, _, socket) do
    case Applications.get(socket.assigns.current_scope, id) do
      nil ->
        {:ok, redirect(socket, to: ~p"/applications")}

      app ->
        {:ok,
         socket
         |> assign(app: app, page_title: "Collections · " <> app.name)
         |> stream_configure(:rows,
           dom_id: fn row ->
             "conversation-" <> Base.url_encode64(row.session_id, padding: false)
           end
         )}
    end
  end

  @impl true
  def handle_params(params, _, socket) do
    %{current_scope: scope, app: app} = socket.assigns

    socket =
      socket
      |> assign(selected: [], form: to_form(%{}, as: :collection), error: nil)
      |> stream(:saved, Collections.list(scope, app.id), reset: true)

    case params do
      %{"collection" => id} ->
        case Collections.open(scope, app.id, id) do
          {:ok, collection, rows} ->
            {:noreply,
             socket
             |> assign(collection: collection, available: %{})
             |> stream(:rows, rows, reset: true)}

          :error ->
            {:noreply,
             socket
             |> put_flash(:error, "Collection unavailable.")
             |> push_patch(to: ~p"/applications/#{app.id}/collections")}
        end

      _ ->
        {:noreply, search(socket, "")}
    end
  end

  defp search(socket, term) do
    %{current_scope: scope, app: app, selected: selected} = socket.assigns
    rows = Collections.search(scope, app.id, term)

    socket
    |> assign(
      collection: nil,
      search: to_form(%{"q" => term}),
      available: Map.new(rows, &{&1.session_id, &1})
    )
    |> stream(:rows, Enum.map(rows, &Map.put(&1, :picked, &1.session_id in selected)),
      reset: true
    )
  end

  @impl true
  def handle_event("search", %{"q" => term}, socket) when is_binary(term),
    do: {:noreply, search(socket, String.slice(term, 0, 150))}

  def handle_event("toggle", %{"session" => id}, socket) do
    %{selected: selected, available: available} = socket.assigns

    case available[id] do
      nil ->
        {:noreply, socket}

      row ->
        next =
          if id in selected, do: List.delete(selected, id), else: [id | selected]

        if length(next) > 20 do
          {:noreply, assign(socket, error: "Choose up to 20 conversations.")}
        else
          {:noreply,
           socket
           |> assign(selected: next, error: nil)
           |> stream_insert(:rows, Map.put(row, :picked, id in next))}
        end
    end
  end

  def handle_event("clear", _, socket),
    do:
      {:noreply,
       search(assign(socket, selected: [], error: nil), socket.assigns.search.params["q"])}

  def handle_event("save", %{"collection" => %{"name" => name}}, socket) when is_binary(name) do
    %{current_scope: scope, app: app, selected: selected} = socket.assigns

    case Collections.create(scope, app.id, name, selected) do
      {:ok, c} ->
        {:noreply,
         push_patch(socket, to: ~p"/applications/#{app.id}/collections?#{[collection: c.id]}")}

      {:error, :unavailable} ->
        {:noreply,
         assign(socket,
           error:
             "Select 1–20 conversations still in this application. Clear the selection and search again."
         )}

      {:error, _} ->
        {:noreply, assign(socket, error: "Choose a unique name from 1 to 80 characters.")}
    end
  end

  def handle_event(
        "remove",
        _,
        %{assigns: %{collection: %{id: id}, app: app, current_scope: scope}} = socket
      ) do
    case Collections.remove(scope, app.id, id) do
      :ok -> {:noreply, push_patch(socket, to: ~p"/applications/#{app.id}/collections")}
      :error -> {:noreply, put_flash(socket, :error, "Collection unavailable.")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-5xl space-y-5">
        <.link navigate={~p"/applications/#{@app.id}/conversations"} class="text-sm text-primary">
          ← {@app.name} / Conversations
        </.link>
        <h1 class="text-3xl font-semibold tracking-tight">Collections</h1>
        <p class="text-base-content/70">
          Save a set of conversations to revisit. Each bookmark follows the session ID across the application’s current routers. Saving makes no provider calls.
        </p>
        <div class="grid gap-5 md:grid-cols-[13rem_minmax(0,1fr)]">
          <aside>
            <.link
              patch={~p"/applications/#{@app.id}/collections"}
              class="btn btn-outline btn-sm w-full"
            >
              New collection
            </.link>
            <div id="collections" phx-update="stream" class="mt-3 space-y-1">
              <.link
                :for={{dom, c} <- @streams.saved}
                id={dom}
                patch={~p"/applications/#{@app.id}/collections?#{[collection: c.id]}"}
                class={[
                  "flex justify-between gap-2 rounded-lg px-3 py-2 text-sm hover:bg-base-200",
                  @collection && @collection.id == c.id && "bg-primary/10 text-primary"
                ]}
              >
                <span class="break-all">{c.name}</span><span>{c.size}</span>
              </.link>
            </div>
          </aside>
          <section class="rounded-2xl border border-base-300 bg-base-100 p-5 space-y-4">
            <%= if @collection do %>
              <div class="flex flex-wrap items-center justify-between gap-3">
                <h2 class="text-xl font-semibold break-all">{@collection.name}</h2>
                <button
                  class="btn btn-ghost btn-sm text-error"
                  phx-click="remove"
                  data-confirm="Remove this collection? The original conversations will remain."
                >
                  Remove collection
                </button>
              </div>
              <p :if={@collection.missing > 0} class="text-sm text-base-content/70">
                {@collection.missing} unavailable in this application
              </p>
            <% else %>
              <.form
                for={@form}
                id="save-collection"
                phx-submit="save"
                class="flex flex-wrap gap-2 items-center"
              >
                <.input
                  field={@form[:name]}
                  required
                  maxlength="80"
                  placeholder="Collection name"
                  aria-label="Collection name"
                />
                <button class="btn btn-primary" disabled={@selected == []}>
                  Save collection · {length(@selected)}/20
                </button>
                <button :if={@selected != []} type="button" phx-click="clear" class="btn btn-ghost">
                  Clear selection
                </button>
              </.form>
              <p :if={@error} role="alert" class="text-error">{@error}</p>
              <.form
                for={@search}
                phx-submit="search"
                id="search-collection"
                class="flex flex-wrap gap-2"
              >
                <.input
                  field={@search[:q]}
                  aria-label="Search by session, name or router"
                  placeholder="Session, name or router"
                />
                <button class="btn">Search</button>
              </.form>
              <p class="text-sm opacity-70">
                Up to 30 recent matches. Your selection stays as you search.
              </p>
            <% end %>
            <div id="collection-rows" phx-update="stream" class="divide-y divide-base-300">
              <p id="empty-collection" class="hidden only:block py-4 text-sm">
                No conversations to show.
              </p>
              <div
                :for={{dom, row} <- @streams.rows}
                id={dom}
                class="flex flex-wrap items-center gap-3 py-3"
              >
                <.link
                  navigate={~p"/sessions/#{row.session_id}/timeline?#{[application_id: @app.id]}"}
                  class="min-w-40 flex-1 hover:text-primary"
                >
                  <span class="font-medium break-all">{row.name || row.session_id}</span>
                  <p class="text-xs opacity-70">
                    {Enum.join(row.routers, " · ")} ·
                    <.local_time id={dom<>"-at"} datetime={row.last_activity} format="datetime" />
                  </p>
                </.link>
                <%= if @collection do %>
                  <.link
                    :if={row.requests > 0}
                    navigate={
                      ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, session_id: row.session_id]}"
                    }
                    class="btn btn-sm btn-ghost text-primary"
                  >
                    Compare
                  </.link>
                <% else %>
                  <button
                    class={["btn btn-sm", row.picked && "btn-primary"]}
                    phx-click="toggle"
                    phx-value-session={row.session_id}
                    aria-pressed={to_string(row.picked)}
                  >
                    {if row.picked, do: "Selected", else: "Add"}
                  </button>
                <% end %>
              </div>
            </div>
          </section>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
