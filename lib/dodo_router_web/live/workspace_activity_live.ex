defmodule DodoRouterWeb.WorkspaceActivityLive do
  use DodoRouterWeb, :live_view

  @impl true
  def mount(_, _, socket) do
    {:ok,
     stream_configure(socket, :entries,
       dom_id: fn row ->
         "entry-#{row.router_id}-#{Base.url_encode64(row.id, padding: false)}"
       end
     )}
  end

  @impl true
  def handle_params(%{"open" => id}, _, %{assigns: %{live_action: :conversations}} = socket)
      when is_binary(id) and byte_size(id) in 1..512 do
    {:noreply, push_navigate(socket, to: detail(:conversations, %{id: id}))}
  end

  def handle_params(%{"open" => id}, _, socket) when is_binary(id) and byte_size(id) in 1..512 do
    kind = socket.assigns.live_action

    case DodoRouter.WorkspaceActivity.lookup(socket.assigns.current_scope, kind, id) do
      [row] -> {:noreply, push_navigate(socket, to: detail(kind, row))}
      _ -> handle_params(%{"q" => id}, nil, socket)
    end
  end

  def handle_params(params, _, socket) do
    kind = socket.assigns.live_action

    title =
      %{sessions: "Sessions", recordings: "Recordings", conversations: "Conversations"}[kind]

    q =
      case params["q"] do
        s when is_binary(s) -> String.slice(s, 0, 150)
        _ -> ""
      end

    page =
      case params["page"] do
        p when is_binary(p) and byte_size(p) <= 6 ->
          case Integer.parse(p) do
            {n, ""} when n > 0 -> n
            _ -> 1
          end

        _ ->
          1
      end

    scope = socket.assigns.current_scope

    rows =
      if kind == :conversations do
        ids = Enum.map(DodoRouter.Routers.list_routers(scope.user), & &1.id)

        DodoRouter.Traces.Conversations.list(scope, ids, q, 31, (page - 1) * 30)
        |> Enum.map(fn c ->
          %{
            id: c.session_id,
            router_id: "all",
            router: Enum.join(c.routers, " · "),
            name: c.name,
            count: c.requests,
            events: c.application_events,
            at: c.last_activity
          }
        end)
      else
        DodoRouter.WorkspaceActivity.search(scope, kind, q, page)
      end

    {:noreply,
     socket
     |> assign(
       page_title: title,
       page: page,
       q: q,
       form: to_form(%{"q" => q}, as: :search),
       more: length(rows) > 30
     )
     |> stream(:entries, Enum.take(rows, 30), reset: true)}
  end

  @impl true
  def handle_event("search", %{"search" => %{"q" => q}}, socket) do
    {:noreply,
     push_patch(socket, to: activity_path(socket.assigns.live_action, q, 1), replace: true)}
  end

  defp activity_path(:conversations, q, page), do: ~p"/conversations?#{[q: q, page: page]}"
  defp activity_path(:sessions, q, page), do: ~p"/sessions?#{[q: q, page: page]}"
  defp activity_path(:recordings, q, page), do: ~p"/recordings?#{[q: q, page: page]}"
  defp detail(:conversations, row), do: ~p"/sessions/#{row.id}/timeline"
  defp detail(:sessions, row), do: ~p"/routers/#{row.router_id}/sessions/#{row.id}"
  defp detail(:recordings, row), do: ~p"/routers/#{row.router_id}/recordings/#{row.id}"

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <h1 class="text-2xl font-semibold tracking-tight">{@page_title}</h1>
      <div :if={@live_action != :recordings} class="my-3 flex items-center gap-2">
        <.link
          navigate={~p"/conversations"}
          id="all-conversations"
          class={[
            "btn btn-sm",
            if(@live_action == :conversations, do: "btn-primary", else: "btn-outline")
          ]}
        >
          <.icon name="hero-queue-list" class="size-4" /> Cross-router timelines
        </.link>
        <.link
          navigate={~p"/sessions"}
          class={["btn btn-sm", if(@live_action == :sessions, do: "btn-primary", else: "btn-ghost")]}
        >
          By router
        </.link>
      </div>
      <p class="mt-1 text-sm text-base-content/65">
        {if @live_action != :recordings,
          do: "Find a conversation or job across your routers.",
          else:
            "Open a capture to inspect requests or compare models. Start a recording from a router."}
      </p>
      <.link
        :if={@live_action == :conversations}
        navigate={~p"/experiments"}
        class="btn btn-sm btn-outline mb-3"
      >
        Experiments →
      </.link>
      <DodoRouterWeb.ReplayLab.lab :if={@live_action == :conversations} />
      <details id="investigation-help" class="mt-2 text-xs text-base-content/70">
        <summary class="cursor-pointer">Keyboard shortcuts (?)</summary>
        J/K select · Enter opens · C copies ID · F searches
      </details>
      <span id="request-copy-result" class="text-xs text-primary"></span>
      <.form
        for={@form}
        id="activity-search"
        phx-change="search"
        phx-submit="search"
        class="my-5 max-w-lg"
      >
        <.input
          type="search"
          field={@form[:q]}
          phx-debounce="300"
          placeholder="Search by name, ID or router"
          maxlength="150"
        />
      </.form>
      <div
        id="workspace-entries"
        phx-update="stream"
        class="divide-y divide-base-300 rounded-xl border border-base-300 bg-base-100"
      >
        <div id="no-entries" class="hidden only:block p-8">
          {if @q == "", do: "No entries on this page.", else: "No matches. Try another name or ID."}
          <.link navigate={~p"/routers"} class="text-primary">Open routers</.link>
        </div>
        <.link
          :for={{id, row} <- @streams.entries}
          id={id}
          data-entry-id={row.id}
          navigate={detail(@live_action, row)}
          class="flex items-center gap-5 px-5 py-4 hover:bg-base-200 transition-colors"
        >
          <span class="min-w-0 flex-1">
            <span class="block truncate font-semibold">{row.name || row.id}</span><span class="block truncate text-sm text-base-content/60">{row.router} · {row.id}</span>
          </span>
          <span class="text-sm">
            {if @live_action != :recordings,
              do: ngettext("%{count} request", "%{count} requests", row.count),
              else: row.status}
            <span :if={@live_action == :conversations}> ·    {pluralize(row.events, "event")}</span>
          </span>
          <.local_time
            id={"time-"<>id}
            datetime={row.at}
            format="datetime"
            class="text-sm tabular-nums"
          />
          <.icon name="hero-chevron-right" class="size-4" />
        </.link>
      </div>
      <div class="mt-4 flex gap-3">
        <.link :if={@page > 1} patch={activity_path(@live_action, @q, @page - 1)} class="btn btn-sm">
          Newer
        </.link>
        <.link :if={@more} patch={activity_path(@live_action, @q, @page + 1)} class="btn btn-sm">
          Older
        </.link>
      </div>
    </Layouts.app>
    """
  end
end
