defmodule DodoRouterWeb.ApplicationCollectionsLive do
  use DodoRouterWeb, :live_view
  alias DodoRouter.{Applications, Applications.Collections, Recordings}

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
  def handle_params(%{"filter" => "captures"} = params, _, socket) do
    q = if is_binary(params["q"]), do: String.slice(params["q"], 0, 150), else: ""

    page =
      with value when is_binary(value) and byte_size(value) <= 6 <- params["page"],
           {n, ""} when n in 1..100_000 <- Integer.parse(value) do
        n
      else
        _ -> 1
      end

    {:noreply,
     socket
     |> assign(captures?: true, q: q, page: page, search: to_form(%{"q" => q}), collection: nil)
     |> load_captures()}
  end

  def handle_params(params, _, socket) do
    %{current_scope: scope, app: app} = socket.assigns

    socket =
      socket
      |> assign(captures?: false, selected: [], form: to_form(%{}, as: :collection), error: nil)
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
  def handle_event(
        "start_capture",
        %{"capture" => %{"route" => id} = attrs},
        %{assigns: %{captures?: true}} = socket
      ) do
    %{current_scope: scope, app: app} = socket.assigns

    with %{routers: routes} <- Applications.get(scope, app.id),
         %{} = route <- Enum.find(routes, &(&1.id == id)),
         name when is_binary(name) <- Map.get(attrs, "name", ""),
         nil <- Recordings.get_active_recording(route),
         {:ok, _} <- Recordings.start_recording(route, %{name: String.trim(name)}) do
      {:noreply,
       socket |> put_flash(:info, "Capture started on #{route.name}.") |> load_captures()}
    else
      _ ->
        {:noreply,
         socket
         |> put_flash(:error, "Could not start capture. Check the route and active captures.")
         |> load_captures()}
    end
  end

  def handle_event(
        "stop_capture",
        %{"id" => id},
        %{assigns: %{captures?: true}} = socket
      ) do
    %{current_scope: scope, app: app} = socket.assigns

    with %{routers: routes} <- Applications.get(scope, app.id),
         %{status: "recording"} = capture <- Recordings.get_recording(scope.user, id),
         true <- Enum.any?(routes, &(&1.id == capture.router_id)),
         {:ok, _} <- Recordings.stop_recording(capture) do
      {:noreply, socket |> put_flash(:info, "Capture stopped.") |> load_captures()}
    else
      _ ->
        {:noreply,
         socket |> put_flash(:error, "This capture is no longer available.") |> load_captures()}
    end
  end

  def handle_event(event, _, socket) when event in ["start_capture", "stop_capture"],
    do: {:noreply, socket}

  def handle_event("search", %{"q" => q}, %{assigns: %{captures?: true}} = socket)
      when is_binary(q) do
    {:noreply,
     push_patch(socket, to: captures_path(socket.assigns.app, String.slice(q, 0, 150), 1))}
  end

  def handle_event(_, _, %{assigns: %{captures?: true}} = socket), do: {:noreply, socket}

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

  defp load_captures(socket) do
    import Ecto.Query, only: [from: 2]
    %{current_scope: scope, app: app, q: q, page: page} = socket.assigns

    case Applications.get(scope, app.id) do
      nil ->
        redirect(socket, to: ~p"/applications")

      current ->
        ids = Enum.map(current.routers, & &1.id)

        active =
          DodoRouter.Repo.all(
            from c in Recordings.Recording,
              where: c.router_id in ^ids and c.status == "recording",
              select: {c.router_id, c}
          )
          |> Map.new()

        available = for route <- current.routers, !active[route.id], do: {route.name, route.id}
        rows = DodoRouter.WorkspaceActivity.captures(scope, ids, q, page)
        counts = Recordings.log_counts(Enum.map(rows, & &1.id))

        socket
        |> assign(
          app: current,
          more: length(rows) > 30,
          active: active,
          available_routes: available,
          capture_form: to_form(%{"name" => ""}, as: :capture)
        )
        |> stream(
          :captures,
          Enum.take(rows, 30) |> Enum.map(&Map.put(&1, :requests, Map.get(counts, &1.id, 0))),
          reset: true
        )
    end
  end

  defp captures_path(app, q, page) do
    options =
      [filter: "captures", q: q, page: page] |> Enum.reject(&(&1 in [{:q, ""}, {:page, 1}]))

    ~p"/applications/#{app.id}/collections?#{options}"
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-5xl space-y-5">
        <.link navigate={~p"/applications/#{@app.id}/conversations"} class="text-sm text-primary">
          ← {@app.name} / Conversations
        </.link>
        <h1 class="text-3xl font-semibold tracking-tight">Saved collections</h1>
        <nav aria-label="Collection type" class="flex flex-wrap gap-1 border-b border-base-300">
          <.link
            :for={
              {id, label, icon, destination, active} <- [
                {"open-saved", "Conversations", "hero-bookmark",
                 ~p"/applications/#{@app.id}/collections", !@captures?},
                {"open-captures", "Request captures", "hero-circle-stack", captures_path(@app, "", 1),
                 @captures?}
              ]
            }
            id={id}
            patch={destination}
            aria-current={active && "page"}
            class={[
              "inline-flex gap-2 items-center px-3 py-2 text-sm font-medium border-b-2 transition-colors",
              if(active,
                do: "text-primary border-primary",
                else: "text-base-content/65 border-transparent hover:text-base-content"
              )
            ]}
          >
            <.icon name={icon} class="size-4" />{label}
          </.link>
        </nav>
        <.captures
          :if={@captures?}
          app={@app}
          active={@active}
          available_routes={@available_routes}
          capture_form={@capture_form}
          search={@search}
          rows={@streams.captures}
          q={@q}
          page={@page}
          more={@more}
        />
        <p :if={!@captures?} class="text-base-content/70">
          Save a set of conversations to revisit. Each bookmark follows the session ID across the application’s current routers. Saving makes no provider calls.
        </p>
        <div :if={!@captures?} class="grid gap-5 md:grid-cols-[13rem_minmax(0,1fr)]">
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

  defp captures(assigns) do
    ~H"""
    <section class="rounded-2xl border border-base-300 bg-base-100 p-5">
      <h2 class="text-lg font-semibold">Capture requests</h2>
      <p :if={@app.routers == []} class="mt-2 text-sm">
        <.link class="link link-primary" navigate={~p"/applications/#{@app.id}/edit"}>
          Add a route
        </.link>
        to start capturing requests.
      </p>
      <div :if={@app.routers != []} class="my-4 rounded-xl bg-base-200/60 p-4 space-y-3">
        <p class="text-sm text-base-content/70">
          Capture all requests on one route until you stop it. Shared routes include traffic from every application using them.
        </p>
        <div
          :for={r <- @app.routers}
          :if={@active[r.id]}
          class="flex items-center gap-3 flex-wrap"
        >
          <% capture = @active[r.id] %>
          <span class="size-2 rounded-full bg-error"></span>
          <span class="grow text-sm">
            {r.name} · {capture.name || "Capturing requests"}
          </span>
          <button
            id={"stop-capture-"<>capture.id}
            class="btn btn-sm"
            phx-click="stop_capture"
            phx-value-id={capture.id}
            phx-disable-with="Stopping…"
          >
            Stop capture
          </button>
        </div>
        <.form
          :if={@available_routes != []}
          id="start-capture"
          for={@capture_form}
          phx-submit="start_capture"
          class="flex items-end flex-wrap gap-3"
        >
          <.input
            field={@capture_form[:route]}
            type="select"
            label="Route"
            options={@available_routes}
            required
          />
          <.input
            field={@capture_form[:name]}
            label="Capture name (optional)"
            maxlength="255"
          />
          <button class="btn btn-primary" phx-disable-with="Starting…">
            Start capture
          </button>
        </.form>
      </div>
      <div class="flex flex-wrap items-center justify-between gap-3">
        <h3 class="font-semibold">Capture history</h3>
        <.form for={@search} id="app-search" phx-submit="search" class="flex gap-2">
          <.input
            field={@search[:q]}
            placeholder="Name, route or capture ID"
            aria-label="Search captures"
          />
          <button class="btn">Find</button>
        </.form>
      </div>
      <details id="investigation-help" class="text-xs text-base-content/65">
        <summary class="cursor-pointer">Keyboard shortcuts</summary>
        J / K select a row · Enter opens · C copies its ID · F searches
      </details>
      <span id="request-copy-result"></span>
      <div id="app-captures" phx-update="stream">
        <p id="no-captures" class="hidden only:block py-4">No matching captures.</p>
        <div
          :for={{dom, row} <- @rows}
          id={dom}
          class="flex flex-wrap items-center gap-3 py-3 border-b border-base-300"
        >
          <.link
            data-entry-id={row.id}
            navigate={
              ~p"/logs?#{[application_id: @app.id, router_id: row.router_id, recording_id: row.id]}"
            }
            class="grow min-w-0 hover:text-primary"
          >
            <p class="font-medium break-all">{row.name || row.id}</p>
            <p class="text-sm text-base-content/70">
              {row.router} · {pluralize(row.requests, "request")} · {row.status} ·
              <.local_time id={dom<>"-time"} datetime={row.at} format="datetime" />
            </p>
          </.link>
          <.link
            :if={row.status == "stopped"}
            class="btn btn-sm btn-ghost"
            navigate={
              ~p"/routers/#{row.router_id}/recordings/#{row.id}/evals/new?#{[application_id: @app.id]}"
            }
          >
            Score responses
          </.link>
        </div>
      </div>
      <nav :if={@page > 1 or @more} aria-label="Capture pages" class="flex flex-wrap gap-2 mt-4">
        <.link :if={@page > 1} patch={captures_path(@app, @q, @page - 1)} class="btn btn-sm">
          Newer
        </.link>
        <.link :if={@more} patch={captures_path(@app, @q, @page + 1)} class="btn btn-sm">Older</.link>
      </nav>
    </section>
    """
  end
end
