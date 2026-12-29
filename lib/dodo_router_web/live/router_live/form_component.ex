defmodule DodoRouterWeb.RouterLive.FormComponent do
  use DodoRouterWeb, :live_component

  alias DodoRouter.Routers

  @impl true
  def render(assigns) do
    ~H"""
    <div>
      <.header>
        {@title}
      </.header>

      <p :if={@action == :new} class="mt-2 mb-5 text-sm text-base-content/70">
        Name a task in {@app.name}, such as Story writing or Narration. Application keys with access to all routes will include this route.
      </p>
      <.simple_form
        for={@form}
        id="router-form"
        phx-target={@myself}
        phx-change="validate"
        phx-submit="save"
      >
        <.input
          field={@form[:name]}
          type="text"
          label="Name"
          phx-mounted={JS.focus()}
          autocomplete="router-name"
        />
        <%!-- The slug is derived from the name and has no visible field, so
              its validation errors (too short, already taken) must surface
              here or the Save button appears to silently do nothing. --%>
        <p
          :for={msg <- Enum.map(@form[:slug].errors, fn {m, _} -> m end)}
          :if={@form.action}
          class="text-error text-sm -mt-2"
        >
          URL name {msg} (derived from the name — try a different one)
        </p>
        <.input
          :if={@action == :edit}
          field={@form[:session_header]}
          type="text"
          label="Session header"
          placeholder="x-session-id"
        />
        <p :if={@action == :edit} class="text-xs text-base-content/50 -mt-2">
          Requests carrying this HTTP header are grouped into sessions.
        </p>
        <.input
          :if={@action == :edit}
          field={@form[:gpt_live_backend]}
          type="text"
          label="GPT-Live tool backend"
          placeholder="Off · e.g. gpt-6-luna"
        />
        <p :if={@action == :edit} class="text-xs text-base-content/70 -mt-2">
          Enter an OpenAI Responses model ID to enable function calls on GPT-Live. The same connection is billed separately for delegated work. Leave blank for audio without tools.
        </p>
        <.input
          :if={@action == :edit}
          field={@form[:speech_provider_key_id]}
          type="select"
          label="Speech synthesis"
          options={@speech_keys}
          prompt="Off"
        />
        <p :if={@action == :edit} class="text-xs text-base-content/60 -mt-2">
          Select an ElevenLabs connection to enable <code>/v1/audio/speech</code>
          for this route. <.link navigate={~p"/providers"} class="link">Manage connections</.link>
        </p>
        <:actions>
          <.button phx-disable-with="Saving...">Save route</.button>
        </:actions>
      </.simple_form>
    </div>
    """
  end

  @impl true
  def update(%{router: router} = assigns, socket) do
    {:ok,
     socket
     |> assign(assigns)
     |> assign_new(:speech_keys, fn ->
       if assigns.action == :edit do
         for key <- DodoRouter.Providers.list_provider_keys(assigns.current_user),
             key.provider_slug == "elevenlabs",
             do: {key.label, key.id}
       else
         []
       end
     end)
     |> assign_new(:form, fn ->
       to_form(Routers.change_router(router))
     end)}
  end

  @impl true
  def handle_event("validate", %{"router" => router_params}, socket) do
    changeset = Routers.change_router(socket.assigns.router, router_params)
    {:noreply, assign(socket, form: to_form(changeset, action: :validate))}
  end

  def handle_event("save", %{"router" => router_params}, socket) do
    save_router(
      socket,
      socket.assigns.action,
      Map.take(router_params, ~w(name session_header speech_provider_key_id gpt_live_backend))
    )
  end

  defp save_router(socket, :edit, router_params) do
    case Routers.update_router(socket.assigns.router, router_params) do
      {:ok, router} ->
        notify_parent({:saved, router})

        {:noreply,
         socket
         |> put_flash(:info, "Route updated successfully")
         |> push_patch(to: socket.assigns.patch)}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  defp save_router(socket, :new, router_params) do
    case Routers.create_route(
           socket.assigns.current_scope,
           socket.assigns.app.id,
           Map.take(router_params, ["name"])
         ) do
      {:ok, router, api_key} ->
        notify_parent({:saved, router, api_key})

        {:noreply, socket}

      {:error, :application_key_failed} ->
        {:noreply,
         put_flash(
           socket,
           :error,
           "Could not issue the first application key. The route was not created."
         )}

      {:error, :missing_application} ->
        {:noreply,
         socket
         |> put_flash(:error, "Application unavailable.")
         |> push_navigate(to: ~p"/applications")}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  defp notify_parent(msg), do: send(self(), {__MODULE__, msg})
end
