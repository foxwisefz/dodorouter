defmodule DodoRouterWeb.RouterLive.Index do
  use DodoRouterWeb, :live_view

  alias DodoRouter.Applications
  alias DodoRouter.Routers.Router

  @impl true
  def mount(params, _session, socket) do
    app = Applications.creation_target(socket.assigns.current_scope, params)

    cond do
      socket.assigns.live_action == :index ->
        {:ok,
         redirect(socket,
           to:
             DodoRouterWeb.ApplicationPath.for_section(
               socket.assigns.current_scope,
               params,
               :routing
             )
         )}

      is_nil(app) ->
        {:ok, redirect(socket, to: ~p"/applications")}

      true ->
        {:ok,
         assign(socket,
           page_title: "Add route",
           app: app,
           router: %Router{},
           saved: nil,
           secret: nil
         )}
    end
  end

  @impl true
  def handle_info({DodoRouterWeb.RouterLive.FormComponent, {:saved, router, api_key}}, socket) do
    {:noreply, assign(socket, saved: router, secret: api_key)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-xl space-y-6">
        <.link
          navigate={~p"/applications/#{@app.id}/routing"}
          class="inline-flex items-center gap-2 text-sm text-base-content/70 hover:text-primary"
        >
          <.icon name="hero-arrow-left" class="size-4" /> {@app.name} · Routing
        </.link>
        <div :if={@saved} class="card-bordered p-6 space-y-4">
          <h1 class="text-2xl font-semibold">{@saved.name} is ready to configure</h1>
          <div :if={@secret} class="space-y-3">
            <h2 class="font-medium">Save your application key</h2>
            <p class="text-sm">
              This key only allows requests to {@saved.name}. Copy it now and store it in your secret manager. It appears once.
            </p>
            <div class="flex items-center gap-3 rounded-xl bg-base-200 p-3">
              <code class="select-all break-all text-sm flex-1" id="new-application-key">
                {@secret}
              </code>
              <button
                id="copy-new-api-key"
                class="btn btn-sm"
                phx-hook="CopyButton"
                data-copy={@secret}
              >
                Copy key
              </button>
            </div>
          </div>
          <p :if={!@secret} class="text-sm">
            Use an existing application key with access to this route or create one in <.link
              navigate={~p"/applications/#{@app.id}/keys"}
              class="link"
            >Application keys</.link>.
          </p>
          <.link
            id="continue-route"
            navigate={~p"/routers/#{@saved}?application_id=#{@app.id}"}
            class="btn btn-primary"
          >
            Configure route
          </.link>
        </div>
        <.live_component
          :if={!@saved}
          module={DodoRouterWeb.RouterLive.FormComponent}
          id="new-route"
          title="Add route"
          action={:new}
          router={@router}
          current_scope={@current_scope}
          app={@app}
        />
      </div>
    </Layouts.app>
    """
  end
end
