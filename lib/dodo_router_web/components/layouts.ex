defmodule DodoRouterWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use DodoRouterWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={show(".phx-client-error #client-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={show(".phx-server-error #server-error") |> JS.remove_attribute("hidden")}
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <div class="card relative flex flex-row items-center border-2 border-base-300 bg-base-300 rounded-full">
      <div class="absolute w-1/3 h-full rounded-full border-1 border-base-200 bg-base-100 brightness-200 left-0 [[data-theme=light]_&]:left-1/3 [[data-theme=dark]_&]:left-2/3 transition-[left]" />

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="system"
      >
        <.icon name="hero-computer-desktop-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="light"
      >
        <.icon name="hero-sun-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>

      <button
        class="flex p-2 cursor-pointer w-1/3"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme="dark"
      >
        <.icon name="hero-moon-micro" class="size-4 opacity-75 hover:opacity-100" />
      </button>
    </div>
    """
  end

  # This lives in the static root layout. Navigation after a LiveView patch
  # reuses the same destination metadata in app.js.
  defp workspace_navigation(assigns) do
    conn = assigns.conn

    candidate =
      case conn.path_info do
        ["applications", id | _] -> id
        _ -> conn.query_params["application_id"]
      end

    app =
      case Ecto.UUID.cast(candidate) do
        {:ok, id} when is_binary(id) -> id
        _ -> nil
      end

    destinations = [
      {"Overview", "hero-home", ~p"/dashboard", ""},
      {"Conversations", "hero-chat-bubble-left-right", ~p"/conversations", "/conversations"},
      {"Experiments", "hero-beaker", ~p"/experiments", "/experiments"},
      {"Routing", "hero-adjustments-horizontal", ~p"/routers", "/routing"},
      {"Costs", "hero-currency-dollar", ~p"/dashboard#kpi-spend", "/costs"},
      {"Connections", "hero-server", ~p"/providers", nil},
      {"Settings", "hero-cog-6-tooth", ~p"/users/settings", nil}
    ]

    assigns = assign(assigns, app_id: app, destinations: destinations)

    ~H"""
    <nav aria-label="Primary" class="flex-1 overflow-y-auto px-3 py-5 space-y-1">
      <p
        data-workspace-heading
        class="sidebar-label px-3 pb-2 text-xs font-semibold uppercase tracking-wider text-base-content/50"
      >
        {if @app_id, do: "Application", else: "Workspace"}
      </p>
      <%= for {label, icon, global, suffix} <- @destinations do %>
        <% target = if @app_id && suffix, do: "/applications/" <> @app_id <> suffix, else: global %>
        <div :if={label == "Connections"} class="my-4 border-t border-base-300/60"></div>
        <a
          href={target}
          title={label}
          data-workspace-url={global}
          data-application-suffix={suffix}
          aria-current={if @conn.request_path == target, do: "page"}
          class="sidebar-item flex items-center gap-2.5 rounded-lg px-3 py-2.5 text-sm text-base-content/70 hover:bg-secondary transition-colors aria-[current=page]:font-semibold aria-[current=page]:text-accent aria-[current=page]:bg-accent/10"
        >
          <.icon name={icon} class="size-4 shrink-0" />
          <span class="sidebar-label">{label}</span>
        </a>
      <% end %>
      <details class="sidebar-section border-t border-base-300/60 pt-3 mt-4">
        <summary class="px-3 py-2 text-xs text-base-content/60 cursor-pointer hover:text-base-content">
          Workspace tools
        </summary>
        <div class="pl-4 py-1 text-sm text-base-content/70">
          <a
            :for={
              {label, path} <- [
                {"Dashboard", ~p"/dashboard"},
                {"Incidents", ~p"/dashboard?router_id=all#incidents"},
                {"Logs", ~p"/logs"},
                {"Sessions by router", ~p"/sessions"},
                {"Recordings", ~p"/recordings"},
                {"Evaluations", ~p"/evals"},
                {"Pipeline Studio", ~p"/experiments/pipelines"},
                {"Playground", ~p"/playground"},
                {"All routers", ~p"/routers"}
              ]
            }
            href={path}
            class="block rounded-lg px-3 py-2 hover:bg-secondary"
          >
            {label}
          </a>
        </div>
      </details>
    </nav>
    <small class="sidebar-label text-base-content/50 px-6 py-4">
      v{Application.spec(:dodo_router, :vsn) |> to_string()}
    </small>
    """
  end
end
