defmodule DodoRouterWeb.RouterLive.Setup do
  use DodoRouterWeb, :live_view

  alias DodoRouter.{Logs, Models, OpenAICodexOAuth, Providers, Routers}
  alias DodoRouter.Proxy.Adapter.Registry
  alias DodoRouterWeb.Components.Charts
  import DodoRouterWeb.ProviderComponents, only: [provider_key_option_label: 1]

  @impl true
  def mount(params, _session, socket) do
    case DodoRouter.Applications.creation_target(socket.assigns.current_scope, params) do
      nil -> {:ok, redirect(socket, to: ~p"/applications")}
      app -> start(assign(socket, :app, app))
    end
  end

  defp start(socket) do
    providers =
      Registry.provider_info()
      |> Map.drop(["test_provider", "openai-codex"])
      |> Enum.map(fn {slug, info} -> {info.name, slug} end)
      |> Enum.sort()

    {:ok,
     socket
     |> assign(
       page_title: "First request",
       providers: providers,
       integration: "claude",
       result: nil,
       device: nil,
       router: nil,
       model: "",
       form: to_form(%{}, as: :connection)
     )
     |> choose_provider()}
  end

  defp choose_provider(socket) do
    keys =
      Providers.list_model_keys(socket.assigns.current_scope.user)
      |> Enum.reject(&(&1.provider_slug == "test_provider"))

    assign(socket, stage: 1, keys: keys, key: nil, device: nil, model: "", message: nil)
  end

  defp choose_model(socket, key) do
    provider = Registry.adapter_provider(key.provider_slug)
    catalog = if provider == "openai-codex", do: "openai", else: provider
    models = Models.offerable_model_ids(catalog, Registry.available_models(provider))
    assign(socket, stage: 2, key: key, models: models, device: nil, message: nil)
  end

  @impl true
  def handle_event(
        "choose_key",
        %{"connection" => %{"key_id" => id}},
        %{assigns: %{stage: 1}} = socket
      ) do
    case Enum.find(socket.assigns.keys, &(&1.id == id)) do
      nil -> {:noreply, assign(socket, message: "Choose one of your provider connections.")}
      key -> {:noreply, choose_model(socket, key)}
    end
  end

  def handle_event("add_key", %{"connection" => params}, %{assigns: %{stage: 1}} = socket) do
    slug = params["provider_slug"]
    token = String.trim(params["api_key"] || "")

    with true <- List.keymember?(socket.assigns.providers, slug, 1) && token != "",
         {:ok, key} <-
           Providers.create_provider_key(
             socket.assigns.current_scope.user,
             %{provider_slug: slug, label: params["label"]},
             token
           ) do
      {:noreply, choose_model(socket, key)}
    else
      false ->
        {:noreply, assign(socket, message: "Choose a provider and enter its key.")}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, assign(socket, message: "Choose a different name for this provider key.")}

      _ ->
        {:noreply, assign(socket, message: "Could not save the provider key. Please try again.")}
    end
  end

  def handle_event("connect_codex", _, %{assigns: %{stage: 1, device: nil}} = socket) do
    case OpenAICodexOAuth.start_device_authorization() do
      {:ok, device} ->
        schedule_poll(device)
        {:noreply, assign(socket, device: device, message: nil)}

      _ ->
        {:noreply, assign(socket, message: "Could not start ChatGPT authorization. Try again.")}
    end
  end

  def handle_event("back", _, %{assigns: %{stage: 3}} = socket),
    do: {:noreply, assign(socket, stage: 2, message: nil)}

  def handle_event("back", _, %{assigns: %{router: nil}} = socket),
    do: {:noreply, choose_provider(socket)}

  def handle_event(
        "choose_model",
        %{"step" => %{"model" => model}},
        %{assigns: %{stage: 2}} = socket
      )
      when is_binary(model) do
    model = String.trim(model)

    if String.length(model) in 1..255 do
      prices =
        Registry.adapter_provider(socket.assigns.key.provider_slug)
        |> Models.get_metered_model(model)

      {:noreply, assign(socket, stage: 3, model: model, prices: prices, message: nil)}
    else
      {:noreply, assign(socket, message: "Choose a text model or enter its model ID.")}
    end
  end

  def handle_event("create", %{"router" => %{"name" => name}}, %{assigns: %{stage: 3}} = socket) do
    %{current_scope: scope, key: key, model: model} = socket.assigns

    case Routers.create_route(scope, socket.assigns.app.id, %{name: name}, {key.id, model}) do
      {:ok, router, secret} ->
        Logs.subscribe_to_logs(router.id)
        {:noreply, assign(socket, stage: 4, router: router, secret: secret, message: nil)}

      {:error, :missing_application} ->
        {:noreply,
         socket
         |> put_flash(:error, "Application unavailable.")
         |> push_navigate(to: ~p"/applications")}

      {:error, :missing_key} ->
        {:noreply,
         socket
         |> choose_provider()
         |> assign(message: "The key is no longer available. Choose a provider again.")}

      {:error, _} ->
        {:noreply,
         assign(socket,
           message:
             "Choose a unique route name with a URL name of 3–50 letters, numbers or dashes."
         )}
    end
  end

  def handle_event("integration", %{"client" => client}, %{assigns: %{stage: 5}} = socket)
      when client in ~w(claude codex sdk), do: {:noreply, assign(socket, :integration, client)}

  def handle_event("test_failed", _, %{assigns: %{stage: 4, result: nil}} = socket) do
    {:noreply,
     assign(socket,
       message:
         "Request did not finish. Check your connection and the route’s requests before retrying."
     )}
  end

  def handle_event(_, _, socket), do: {:noreply, socket}

  @impl true
  def handle_info(
        {:log_created,
         %{router_id: id, traffic_type: "proxy", replayed_from_id: nil, status: status} = log},
        %{assigns: %{stage: 4, router: %{id: id}}} = socket
      )
      when status in ["success", "fallback", "error"] do
    result =
      Map.take(log, [:id, :latency_ms, :final_model, :status, :estimated_cost_usd, :http_status])

    {:noreply,
     assign(socket, result: result, message: nil, stage: if(status == "error", do: 4, else: 5))}
  end

  def handle_info(
        {:poll_device, id},
        %{assigns: %{stage: 1, device: %{device_auth_id: id} = device}} = socket
      ) do
    case OpenAICodexOAuth.complete_device_authorization(id, device.user_code) do
      {:pending, _} ->
        schedule_poll(device)
        {:noreply, socket}

      {:ok, encoded} ->
        attrs = %{
          provider_slug: "openai-codex",
          label: "ChatGPT #{length(socket.assigns.keys) + 1}"
        }

        case Providers.create_provider_key_with_hint(
               socket.assigns.current_scope.user,
               attrs,
               encoded,
               "OAuth"
             ) do
          {:ok, key} ->
            {:noreply, choose_model(socket, key)}

          {:error, reason} ->
            message =
              "ChatGPT authorized, but the connection was not saved. " <>
                DodoRouter.Providers.CredentialError.report(reason)

            {:noreply, assign(socket, device: nil, message: message)}
        end

      _ ->
        {:noreply,
         assign(socket,
           device: nil,
           message: "ChatGPT authorization expired or failed. Try again."
         )}
    end
  end

  def handle_info(_, socket), do: {:noreply, socket}

  defp schedule_poll(device),
    do: Process.send_after(self(), {:poll_device, device.device_auth_id}, device.interval * 1000)

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <section class="mx-auto max-w-2xl pt-5 space-y-6" id="first-request">
        <h1 class="text-3xl tracking-tight font-semibold">Send your first request</h1>
        <ol class="grid grid-cols-4 gap-3">
          <li
            :for={{label, index} <- Enum.with_index(["Provider", "Model", "Route", "Test"], 1)}
            class={[
              "text-sm border-t-2 pt-2 font-medium",
              @stage > index && "border-success",
              @stage == index && "border-primary text-primary",
              @stage < index && "border-base-300 text-base-content/55"
            ]}
          >
            <.icon :if={@stage > index} name="hero-check" class="size-4 text-success" /> {label}
          </li>
        </ol>
        <div class="card-bordered space-y-5">
          <p :if={@message} class="text-error text-sm">{@message}</p>
          <div :if={@stage == 1} class="space-y-5">
            <h2 class="text-xl font-semibold">Connect a provider</h2>
            <p class="text-sm">
              DodoRouter uses this connection to reach the provider. Application keys control which routes your clients can use.
            </p>
            <%= if @device do %>
              <p>
                Enter this code at
                <a
                  href={@device.verification_uri}
                  class="link link-primary"
                  target="_blank"
                  rel="noopener noreferrer"
                >
                  {@device.verification_uri}
                </a>
                to connect ChatGPT.
              </p>
              <code class="text-xl select-all">{@device.user_code}</code>
              <p class="text-sm">Waiting for approval…</p>
              <button phx-click="back" class="btn btn-ghost">Cancel</button>
            <% else %>
              <.form :if={@keys != []} for={@form} id="setup-existing" phx-submit="choose_key">
                <.input
                  field={@form[:key_id]}
                  type="select"
                  label="Your connections"
                  options={Enum.map(@keys, &{provider_key_option_label(&1), &1.id})}
                  required
                />
                <button class="btn btn-primary">Use this connection</button>
              </.form>
              <details open={@keys == []} class="border-t border-base-300 pt-4">
                <summary class="font-medium cursor-pointer">Add a new connection</summary>
                <.form for={@form} id="setup-add-key" phx-submit="add_key" class="mt-4">
                  <.input
                    field={@form[:provider_slug]}
                    type="select"
                    prompt="Select provider"
                    label="Provider and plan"
                    options={@providers}
                    required
                  />
                  <.input
                    field={@form[:api_key]}
                    type="password"
                    label="Provider API key or setup token"
                    autocomplete="off"
                    required
                  />
                  <.input
                    field={@form[:label]}
                    label="Key name (optional)"
                    maxlength="100"
                    placeholder="Production"
                  />
                  <button class="btn btn-primary" phx-disable-with="Saving…">
                    Save and choose model
                  </button>
                </.form>
                <button type="button" phx-click="connect_codex" class="btn btn-ghost mt-3">
                  Connect with ChatGPT instead
                </button>
              </details>
            <% end %>
          </div>
          <div :if={@stage in [2, 3]} class="text-sm text-base-content/70">
            {provider_key_option_label(@key)}
            <span :if={@stage == 3} class="block font-mono">{@model}</span>
            <p
              :if={
                @stage == 3 && @prices && @prices.input_price_per_million &&
                  @prices.output_price_per_million
              }
              class="mt-2 tabular-nums"
            >
              List price · {Charts.format_usd(@prices.input_price_per_million)} input / {Charts.format_usd(
                @prices.output_price_per_million
              )} output per million tokens. Subscription charges may differ.
            </p>
          </div>
          <.form
            :let={f}
            :if={@stage == 2}
            for={to_form(%{"model" => @model}, as: :step)}
            id="setup-model"
            phx-submit="choose_model"
          >
            <h2 class="text-xl font-semibold mb-4">Choose a text model</h2>
            <.input
              field={f[:model]}
              label="Search the catalog or enter an exact model ID"
              list="setup-models"
              maxlength="255"
              required
            />
            <datalist id="setup-models"><option :for={model <- @models} value={model} /></datalist>
            <button class="btn btn-primary">Continue</button>
            <button type="button" phx-click="back" class="btn btn-ghost">Back</button>
          </.form>
          <.form
            :let={f}
            :if={@stage == 3}
            for={to_form(%{}, as: :router)}
            id="setup-router"
            phx-submit="create"
          >
            <h2 class="text-xl font-semibold mb-4">Name a route in {@app.name}</h2>
            <.input
              field={f[:name]}
              label="Route name"
              placeholder="Customer support"
              required
            />
            <p class="mb-4 text-sm">
              Sets this model as primary. Application keys with access to all routes will include this route. No request will be sent yet.
            </p>
            <button class="btn btn-primary" phx-disable-with="Creating…">Create route</button>
            <button type="button" phx-click="back" class="btn btn-ghost">Back</button>
          </.form>
          <div :if={@stage in [4, 5]} class="space-y-4">
            <p class="text-sm text-base-content/70">{@router.name} · {@model}</p>
            <div :if={@secret} class="space-y-3">
              <h2 class="font-semibold">Save your application key before leaving</h2>
              <p class="text-sm">
                This key only allows requests to {@router.name}. It appears once. Store it in your app’s secret manager.
              </p>
              <div class="rounded-lg bg-base-200 flex items-center p-3 gap-3">
                <code class="text-sm select-all break-all flex-1" id="setup-router-key">
                  {@secret}
                </code>
                <button
                  id="copy-setup-key"
                  phx-hook="CopyButton"
                  class="btn btn-sm"
                  data-copy={@secret}
                >
                  Copy key
                </button>
              </div>
            </div>
            <div :if={@stage == 4} class="space-y-3">
              <div :if={!@secret} class="space-y-2">
                <p class="text-sm">
                  Use a key with access to this route or
                  <.link
                    href={~p"/applications/#{@app.id}/keys"}
                    target="_blank"
                    rel="noopener"
                    class="link"
                  >
                    create an application key
                  </.link>
                  in a new tab.
                </p>
                <.input
                  type="password"
                  label="Application key"
                  id="setup-existing-key"
                  name="application_key"
                  value=""
                  autocomplete="off"
                  required
                />
              </div>
              <h2 class="font-semibold">Test your route</h2>
              <p class="text-sm">
                Send “Reply with the word pong.” to {provider_key_option_label(@key)} through this route. This uses real traffic and your provider may charge you.
              </p>
              <button
                id="setup-send"
                phx-hook="SetupTest"
                class="btn btn-primary"
                data-slug={@router.slug}
                data-codex={to_string(@key.provider_slug == "openai-codex")}
              >
                Send test request
              </button>
            </div>
            <div :if={@result} class="border-t border-base-300 pt-4 space-y-3">
              <p :if={@stage == 4} id="setup-failure" class="text-error">
                Request failed {if @result.http_status, do: "· HTTP #{@result.http_status}"}. Inspect the trace before retrying.
              </p>
              <div :if={@stage == 5} id="setup-delivered">
                <h2 class="text-lg font-semibold text-success">First response delivered</h2>
                <p class="tabular-nums">
                  {@result.final_model} · {Charts.format_ms(@result.latency_ms)}
                  <span :if={@result.estimated_cost_usd}>
                    · {Charts.format_usd(@result.estimated_cost_usd)}
                  </span>
                </p>
              </div>
              <.link
                id="setup-trace"
                href={~p"/logs/#{@result.id}?tab=trace"}
                target="_blank"
                rel="noopener noreferrer"
                class="link link-primary"
              >
                Inspect the trace
              </.link>
              <p class="text-sm text-base-content/70">
                Follow the provider attempt, then compare the prompt and response.
              </p>
            </div>
            <div
              :if={@stage == 5}
              id="setup-integrations"
              class="space-y-2 border-t border-base-300 pt-4"
            >
              <h3 class="font-semibold">Connect your app</h3>
              <p class="text-sm">
                Save the key above as <code>DODO_ROUTER_API_KEY</code>
                in your environment. Choose your client for the next step.
              </p>
              <div class="flex gap-2">
                <button
                  :for={
                    {client, label} <- [
                      {"claude", "Claude Code"},
                      {"codex", "Codex"},
                      {"sdk", "Python / Node.js"}
                    ]
                  }
                  type="button"
                  phx-click="integration"
                  phx-value-client={client}
                  id={"setup-client-#{client}"}
                  class={["btn btn-sm", @integration == client && "btn-neutral"]}
                >
                  {label}
                </button>
              </div>
              <.client_config
                integration={@integration}
                base={DodoRouterWeb.Endpoint.url() <> "/r/" <> @router.slug}
              />
            </div>
            <.link class="link text-sm" navigate={~p"/routers/#{@router}?application_id=#{@app.id}"}>
              Open route settings and code examples
            </.link>
          </div>
        </div>
      </section>
    </Layouts.app>
    """
  end

  defp client_config(assigns) do
    {instruction, snippet, guide} =
      case assigns.integration do
        "claude" ->
          {"Set these variables in the shell where you launch Claude Code.",
           ~s(export ANTHROPIC_BASE_URL="#{assigns.base}"\nexport ANTHROPIC_AUTH_TOKEN="$DODO_ROUTER_API_KEY"),
           "integrations/claude-code"}

        "codex" ->
          {"Merge these settings into ~/.codex/config.toml. Put model_provider and model above any table headings.",
           """
           model_provider = "dodorouter"
           model = "default"

           [model_providers.dodorouter]
           name = "DodoRouter"
           base_url = "#{assigns.base}/v1"
           env_key = "DODO_ROUTER_API_KEY"
           wire_api = "responses"
           supports_websockets = false
           """, "integrations/codex-cli"}

        "sdk" ->
          {"Use this base URL with the OpenAI SDK. Pass DODO_ROUTER_API_KEY as your API key and default as the model.",
           assigns.base <> "/v1", "api/sdks"}
      end

    assigns = assign(assigns, instruction: instruction, snippet: snippet, guide: guide)

    ~H"""
    <p class="text-sm">{@instruction}</p>
    <pre class="bg-base-200 rounded-lg p-3 text-xs overflow-auto"><code>{@snippet}</code></pre>
    <button
      type="button"
      class="btn btn-sm"
      id={"copy-config-#{@integration}"}
      phx-hook="CopyButton"
      data-copy={@snippet}
    >
      Copy settings
    </button>
    <a
      class="ml-2 link text-sm"
      href={"https://www.dodorouter.com/docs/#{@guide}/"}
      target="_blank"
      rel="noopener noreferrer"
    >
      Integration guide
    </a>
    """
  end
end
