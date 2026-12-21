defmodule DodoRouterWeb.RouterLive.Connect do
  use DodoRouterWeb, :html

  alias DodoRouterWeb.RouterLive.AudioExamples

  @formats [
    {"openai_chat", "OpenAI Chat"},
    {"openai_responses", "OpenAI Responses"},
    {"anthropic", "Anthropic Messages"},
    {"openai_realtime", "OpenAI Realtime"},
    {"gemini_live", "Gemini Live"},
    {"chat_audio", "Chat audio clips"}
  ]
  @live_formats ~w(openai_realtime gemini_live)
  @sdk_clients [{"python", "Python"}, {"node", "Node.js"}]

  def formats, do: @formats

  def clients(format) when format in @live_formats,
    do: [{"websocket", "WebSocket CLI"} | @sdk_clients]

  def clients(_format), do: [{"curl", "cURL"} | @sdk_clients]

  attr :application_id, :string, default: nil
  attr :router, :map, required: true
  attr :format, :string, required: true
  attr :language, :string, required: true
  attr :collapsed, :boolean, required: true
  attr :result, :map, default: nil

  def panel(assigns) do
    ~H"""
    <section id="connect" aria-labelledby="connect-heading" class="card-bordered mb-8 scroll-mt-4">
      <h2 id="connect-heading">
        <button
          id="connect-toggle"
          type="button"
          phx-click="toggle_connect"
          aria-expanded={to_string(!@collapsed)}
          aria-controls="connect-body"
          class="group flex min-h-11 w-full items-center justify-between gap-3 rounded text-left"
        >
          <span class="flex items-center gap-2 text-lg font-semibold tracking-tight group-hover:text-primary">
            <.icon name="hero-code-bracket" class="size-5 text-primary" /> Connect your app
          </span>
          <span :if={@collapsed} class="ml-auto mr-1 text-xs font-normal text-base-content/60">
            HTTP &amp; voice APIs
          </span>
          <.icon
            name="hero-chevron-down"
            class="size-4 -rotate-90 text-base-content/60 transition-transform group-aria-expanded:rotate-0"
          />
        </button>
      </h2>
      <div id="connect-body" hidden={@collapsed}>
        <.example
          :if={!@collapsed}
          application_id={@application_id}
          router={@router}
          format={@format}
          language={@language}
        />
      </div>
      <div id="connect-result" role="status">
        <div
          :if={@result}
          class="mt-3 flex flex-wrap items-center gap-x-3 gap-y-1 border-t border-base-300 pt-3 text-sm"
        >
          <% failed? = @result.status == "error" %>
          <%= if failed? do %>
            <span class="inline-flex items-center gap-2">
              <.icon name="hero-exclamation-circle" class="size-4 text-error" /> Request failed
            </span>
          <% else %>
            <span class="inline-flex items-center gap-2">
              <.icon name="hero-check-circle" class="size-4 text-success" /> First response received
              <span :if={@result[:latency_ms]} class="tabular-nums">
                in {DodoRouterWeb.Components.Charts.format_ms(@result.latency_ms)}
              </span>
            </span>
          <% end %>
          <.link
            id="connect-trace"
            navigate={
              ~p"/logs/#{@result.request_id}?#{[tab: "trace", return_to: ~p"/routers/#{@router}"]}"
            }
            class="link link-primary"
          >
            {if failed?, do: "Inspect failure", else: "View trace"}
          </.link>
        </div>
      </div>
    </section>
    """
  end

  defp example(assigns) do
    root = DodoRouterWeb.Endpoint.url() <> "/r/" <> assigns.router.slug
    url = connection_url(assigns.format, assigns.language, root)

    socket_url =
      if assigns.format in @live_formats, do: connection_url(assigns.format, "websocket", root)

    assigns =
      assign(assigns,
        url: url,
        socket_url: socket_url,
        url_label:
          cond do
            url == socket_url -> "WebSocket URL"
            assigns.language == "curl" -> "Request URL"
            true -> "SDK base URL"
          end,
        snippet: String.trim_trailing(snippet(assigns.format, assigns.language, url)),
        install: install_command(assigns.format, assigns.language, url),
        key_check:
          ~s(curl -i "#{root}/v1/models" \\\n  -H "Authorization: Bearer $DODO_ROUTER_API_KEY")
      )

    ~H"""
    <div class="mt-3 space-y-4">
      <div class="grid gap-4 lg:grid-cols-[minmax(0,3fr)_minmax(0,2fr)]">
        <fieldset class="min-w-0">
          <legend class="mb-1.5 text-sm font-medium">API</legend>
          <div class="grid grid-cols-3 gap-1 rounded-lg bg-base-200 p-1">
            <button
              :for={{format, label} <- formats()}
              id={"connect-format-#{format}"}
              type="button"
              phx-click="set_api_format"
              phx-value-format={format}
              aria-pressed={to_string(format == @format)}
              class={choice_class(format == @format)}
            >
              {label}
            </button>
          </div>
        </fieldset>
        <fieldset class="min-w-0">
          <legend class="mb-1.5 text-sm font-medium">Client</legend>
          <div class="grid grid-cols-3 gap-1 rounded-lg bg-base-200 p-1">
            <button
              :for={{language, label} <- clients(@format)}
              id={"connect-client-#{language}"}
              type="button"
              phx-click="set_code_language"
              phx-value-language={language}
              aria-pressed={to_string(language == @language)}
              class={choice_class(language == @language)}
            >
              {label}
            </button>
          </div>
        </fieldset>
      </div>

      <.url_row id="connect-url" label={@url_label} url={@url} />
      <.url_row
        :if={@socket_url && @socket_url != @url}
        id="websocket-url"
        label="WebSocket URL"
        url={@socket_url}
      />

      <div id="connect-credentials" class="space-y-1 text-sm text-base-content/75">
        <p>
          Set <code class="font-medium text-base-content">DODO_ROUTER_API_KEY</code>
          to an active
          <.link
            navigate={
              if @application_id,
                do: ~p"/applications/#{@application_id}/keys",
                else: ~p"/api-keys" <> "#router-#{@router.id}"
            }
            class="link link-primary"
          >
            {if @application_id, do: "application key", else: "route key"}
          </.link>
          with access to this route. Keep the upstream provider key in DodoRouter.
        </p>
        <p>
          Set up a coding client ·
          <a
            class="link link-primary"
            href="https://www.dodorouter.com/docs/integrations/claude-code/"
          >
            Claude Code
          </a>
          ·
          <a class="link link-primary" href="https://www.dodorouter.com/docs/integrations/codex-cli/">
            Codex
          </a>
        </p>
        <p :if={@format == "openai_realtime"}>
          Choose an OpenAI Realtime model such as <code>gpt-realtime-2.1</code>
          with an OpenAI API key or a Codex connection with Realtime access.
          <a class="link link-primary" href="https://www.dodorouter.com/docs/api/realtime/">
            Stream audio with OpenAI Realtime
          </a>
        </p>
        <p :if={@format == "gemini_live"}>
          On a Google routing step, select an AI Studio key and a Live model such as
          <code>gemini-4-live</code>
          or <code>gemini-3.8-live</code>. To use GPT with the same client, put an OpenAI
          Realtime step first using an API key or eligible Codex connection. Reconnect without a resumption handle.
          <a class="link link-primary" href="https://www.dodorouter.com/docs/api/gemini-live/">
            Stream audio with Gemini Live
          </a>
        </p>
        <p :if={@format == "chat_audio"}>
          Choose a Chat Completions audio model such as <code>gpt-audio-1.5</code>.
          <a
            class="link link-primary"
            href="https://www.dodorouter.com/docs/api/chat-completions/#audio-input-and-output"
          >
            Send a clip and save spoken audio
          </a>
        </p>
        <p :if={@install}>
          Install the client with <code class="text-base-content">{@install}</code>.
        </p>
      </div>

      <div class="overflow-hidden rounded-lg border border-base-300">
        <div class="flex items-center justify-between gap-2 border-b border-base-300 bg-base-200/60 px-3">
          <span class="font-mono text-xs font-medium text-base-content/70">
            {%{
              "curl" => "Terminal",
              "websocket" => "Terminal",
              "python" => "example.py",
              "node" => "example.mjs"
            }[@language]}
          </span>
          <.copy_button id="copy-snippet" text={@snippet} label="Copy request example" />
        </div>
        <pre
          tabindex="0"
          aria-label="Request example"
          class="overflow-x-auto bg-base-200/30 p-4 text-xs leading-relaxed sm:text-sm"
        ><code>{@snippet}</code></pre>
      </div>

      <details id="connect-key-check" class="group">
        <summary class="flex min-h-11 cursor-pointer list-none items-center gap-2 text-sm font-medium hover:text-primary">
          <.icon name="hero-chevron-right" class="size-3.5 transition-transform group-open:rotate-90" />
          Check your URL and key
        </summary>
        <p class="mb-2 text-sm text-base-content/70">
          Run this in your terminal. A 200 response with model ID <code>{@router.slug}</code> confirms
          your credentials. This check uses no model tokens.
        </p>
        <div class="flex flex-wrap items-start justify-between gap-x-3 rounded-lg bg-base-200/60 px-3 py-2">
          <pre
            tabindex="0"
            aria-label="Credential check"
            class="min-w-0 flex-auto overflow-x-auto py-2 text-xs"
          ><code>{@key_check}</code></pre>
          <.copy_button id="copy-key-check" text={@key_check} label="Copy credential check" />
        </div>
      </details>
    </div>
    """
  end

  defp choice_class(selected) do
    [
      "min-h-11 rounded-md px-1 text-xs leading-tight transition-colors sm:px-2 sm:text-sm",
      selected && "bg-base-100 font-semibold text-base-content shadow-sm",
      !selected && "text-base-content/70 hover:bg-base-100/60 hover:text-base-content"
    ]
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :url, :string, required: true

  defp url_row(assigns) do
    ~H"""
    <div class="flex items-center gap-3 rounded-lg border border-base-300 px-3 py-2">
      <div class="min-w-0 flex-1">
        <p id={@id <> "-label"} class="mb-0.5 text-xs font-medium text-base-content/70">{@label}</p>
        <code id={@id} class="select-all break-all text-sm">{@url}</code>
      </div>
      <.copy_button id={"copy-" <> @id} text={@url} label="Copy URL" described_by={@id <> "-label"} />
    </div>
    """
  end

  attr :id, :string, required: true
  attr :text, :string, required: true
  attr :label, :string, required: true
  attr :described_by, :string, default: nil

  defp copy_button(assigns) do
    ~H"""
    <button
      id={@id}
      type="button"
      phx-hook="CopyButton"
      phx-update="ignore"
      data-copy={@text}
      aria-label={@label}
      aria-describedby={@described_by}
      title={@label}
      class="inline-flex min-h-11 min-w-14 shrink-0 items-center justify-center gap-1.5 rounded-md px-2 text-xs font-medium text-base-content/70 transition-colors hover:bg-base-200 hover:text-base-content"
    >
      <.icon name="hero-clipboard" class="size-3.5" /> Copy
    </button>
    """
  end

  defp connection_url("gemini_live", "node", root), do: root
  # The Google Python SDK forces TLS. Use a native WebSocket on plain HTTP instances.
  defp connection_url("gemini_live", "python", "https://" <> _ = root), do: root

  defp connection_url(format, _language, root) when format in @live_formats do
    suffix =
      case format do
        "openai_realtime" ->
          "/v1/realtime"

        "gemini_live" ->
          "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent"
      end

    uri = URI.new!(root <> suffix)
    URI.to_string(%{uri | scheme: if(uri.scheme == "https", do: "wss", else: "ws")})
  end

  defp connection_url(format, "curl", root) when format in ~w(openai_chat chat_audio),
    do: root <> "/v1/chat/completions"

  defp connection_url("openai_responses", "curl", root), do: root <> "/v1/responses"
  defp connection_url("anthropic", "curl", root), do: root <> "/v1/messages"
  # Anthropic SDKs append /v1/messages, OpenAI SDKs append an unversioned resource path.
  defp connection_url("anthropic", _language, root), do: root
  defp connection_url(_format, _language, root), do: root <> "/v1"

  defp install_command("gemini_live", "python", "ws://" <> _),
    do: "python -m pip install websocket-client"

  defp install_command("gemini_live", "python", _url), do: "python -m pip install google-genai"
  defp install_command("gemini_live", "node", _url), do: "npm install @google/genai"

  defp install_command("openai_realtime", "python", _url),
    do: "python -m pip install websocket-client"

  defp install_command("openai_realtime", "node", _url), do: "npm install ws"
  defp install_command("anthropic", "python", _url), do: "python -m pip install anthropic"
  defp install_command("anthropic", "node", _url), do: "npm install @anthropic-ai/sdk"
  defp install_command(_format, "python", _url), do: "python -m pip install openai"
  defp install_command(_format, "node", _url), do: "npm install openai"
  defp install_command(_format, terminal, _url) when terminal in ["curl", "websocket"], do: nil

  defp snippet(format, language, url) when format in ~w(openai_realtime gemini_live chat_audio),
    do: AudioExamples.snippet(format, language, url)

  defp snippet("openai_chat", "curl", url) do
    """
    curl "#{url}" \\
      -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \\
      -H "Content-Type: application/json" \\
      -d '{"model": "default", "messages": [{"role": "user", "content": "Hello!"}]}'
    """
  end

  defp snippet("openai_chat", "python", url) do
    """
    import os
    from openai import OpenAI

    client = OpenAI(
        base_url="#{url}",
        api_key=os.environ["DODO_ROUTER_API_KEY"]
    )

    response = client.chat.completions.create(
        model="default",  # model is set by routing
        messages=[{"role": "user", "content": "Hello!"}]
    )
    print(response.choices[0].message.content)
    """
  end

  defp snippet("openai_chat", "node", url) do
    """
    import OpenAI from 'openai';

    const client = new OpenAI({
      baseURL: '#{url}',
      apiKey: process.env.DODO_ROUTER_API_KEY
    });

    const response = await client.chat.completions.create({
      model: 'default',  // model is set by routing
      messages: [{ role: 'user', content: 'Hello!' }]
    });
    console.log(response.choices[0].message.content);
    """
  end

  defp snippet("openai_responses", "curl", url) do
    """
    curl "#{url}" \\
      -H "Authorization: Bearer $DODO_ROUTER_API_KEY" \\
      -H "Content-Type: application/json" \\
      -d '{"model": "default", "input": "Hello!"}'
    """
  end

  defp snippet("openai_responses", "python", url) do
    """
    import os
    from openai import OpenAI

    client = OpenAI(
        base_url="#{url}",
        api_key=os.environ["DODO_ROUTER_API_KEY"]
    )

    response = client.responses.create(
        model="default",  # model is set by routing
        input="Hello!"
    )
    print(response.output_text)
    """
  end

  defp snippet("openai_responses", "node", url) do
    """
    import OpenAI from 'openai';

    const client = new OpenAI({
      baseURL: '#{url}',
      apiKey: process.env.DODO_ROUTER_API_KEY
    });

    const response = await client.responses.create({
      model: 'default',  // model is set by routing
      input: 'Hello!'
    });
    console.log(response.output_text);
    """
  end

  defp snippet("anthropic", "curl", url) do
    """
    curl "#{url}" \\
      -H "x-api-key: $DODO_ROUTER_API_KEY" \\
      -H "Content-Type: application/json" \\
      -H "anthropic-version: 2023-06-01" \\
      -d '{
        "model": "default",
        "max_tokens": 1024,
        "messages": [{"role": "user", "content": "Hello!"}]
      }'
    """
  end

  defp snippet("anthropic", "python", url) do
    """
    import os
    import anthropic

    client = anthropic.Anthropic(
        base_url="#{url}",
        api_key=os.environ["DODO_ROUTER_API_KEY"]
    )

    response = client.messages.create(
        model="default",  # model is set by routing
        max_tokens=1024,
        messages=[{"role": "user", "content": "Hello!"}]
    )
    print(response.content[0].text)
    """
  end

  defp snippet("anthropic", "node", url) do
    """
    import Anthropic from '@anthropic-ai/sdk';

    const client = new Anthropic({
      baseURL: '#{url}',
      apiKey: process.env.DODO_ROUTER_API_KEY
    });

    const response = await client.messages.create({
      model: 'default',  // model is set by routing
      max_tokens: 1024,
      messages: [{ role: 'user', content: 'Hello!' }]
    });
    console.log(response.content[0].text);
    """
  end
end
