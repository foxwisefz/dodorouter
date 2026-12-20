defmodule DodoRouterWeb.OpportunityPanel do
  use DodoRouterWeb, :html

  def panel(assigns) do
    ~H"""
    <section
      id={if @mode == :overview, do: "opportunities", else: "experiment-discovery"}
      class="rounded-2xl border border-base-300 bg-base-100 shadow-sm"
    >
      <.async_result :let={report} assign={@opportunity}>
        <:loading>
          <p class="p-5 animate-pulse text-sm">
            Checking production traffic and available comparisons…
          </p>
        </:loading>
        <:failed>
          <div class="p-5 text-sm">
            We couldn't check recent traffic.
            <button class="btn btn-sm" phx-click="refresh_opportunities">Try again</button>
          </div>
        </:failed>
        <.content report={report} app={@app} mode={@mode} />
      </.async_result>
    </section>
    """
  end

  defp content(assigns) do
    {trials, signals} = Enum.split_with(assigns.report["opportunities"], &(&1["kind"] == "trial"))
    items = if assigns.mode == :overview, do: signals ++ trials, else: trials

    assigns =
      assign(assigns, items: items, signals: signals, manual: assigns.report["manual_path"])

    ~H"""
    <header class="flex flex-wrap items-center justify-between gap-3 px-5 pt-4">
      <h2 class="flex gap-2 items-center font-semibold text-lg">
        <.icon name="hero-light-bulb" class="size-5 text-primary" />
        {if @mode == :overview, do: "Where to focus", else: "Worth testing"}
      </h2>
      <button
        class="btn btn-sm btn-ghost"
        phx-click="refresh_opportunities"
        phx-disable-with="Checking…"
      >
        <.icon name="hero-arrow-path" class="size-4" /> Refresh
      </button>
    </header>
    <%= if @items == [] do %>
      <div class="p-5 space-y-3 text-sm">
        <%= if @manual do %>
          <p>
            Found {@manual["count"]} eligible {if @manual["count"] == 1,
              do: "example",
              else: "examples"} with {@manual["model"]} on {@manual["router"]}. Pick a challenger to compare on the same prompts.
          </p>
          <.link
            id="compare-application"
            navigate={
              ~p"/experiments/pipelines/from-traffic?#{[application_id: @app.id, path: @manual["id"]]}"
            }
            class="btn btn-sm btn-primary"
          >
            Choose a writer
          </.link>
        <% else %>
          <p :if={@mode == :overview}>
            No qualifying changes in production traffic. Each route needs at least 20 requests in each of the last two 24-hour periods.
          </p>
          <p>
            To compare answers, send a text request with prompt capture enabled and a provider connection. You can also replay a recorded conversation.
          </p>
          <div class="flex flex-wrap gap-2">
            <.link navigate={~p"/applications/#{@app.id}/routing"} class="btn btn-sm">
              Check routing
            </.link>
            <.link navigate={~p"/applications/#{@app.id}/conversations"} class="btn btn-sm btn-ghost">
              Browse conversations
            </.link>
          </div>
        <% end %>
      </div>
    <% else %>
      <.card item={hd(@items)} app={@app} mode={@mode} first={true} signals={@signals} />
      <details
        :if={length(@items) > 1}
        open={@mode == :experiments}
        class="group border-t border-base-200"
      >
        <summary class="cursor-pointer px-5 py-3 text-sm font-medium text-primary hover:bg-primary/5">
          {length(@items) - 1} more {if length(@items) == 2, do: "opportunity", else: "opportunities"}
        </summary>
        <.card
          :for={item <- tl(@items)}
          item={item}
          app={@app}
          mode={@mode}
          first={false}
          signals={@signals}
        />
      </details>
    <% end %>
    <details
      :if={@mode == :overview}
      class="border-t border-base-200 px-5 py-3 text-xs text-base-content/70"
    >
      <summary class="cursor-pointer font-medium">How does Dodo choose what to show?</summary>
      <p class="mt-2">
        We compare each route’s last 24 hours with the preceding 24. Both need 20 production requests. Failures and fallbacks come first, then slower first bytes and higher list cost. We show up to five changes and three test ideas.
      </p>
      <p class="mt-2">
        Failures or fallbacks need at least five recent cases and a rise of five percentage points. Time or cost must rise 30% and at least 200 ms or $0.001, with 20 measurements covering 80% of served responses or requests respectively in each period. Traffic mix can change. Check the requests before drawing conclusions.
      </p>
    </details>
    <details
      :if={@mode == :overview}
      id="connect-opportunity-agent"
      class="border-t border-base-200 px-5 py-3 text-sm"
    >
      <summary class="cursor-pointer font-medium">Connect a coding agent</summary>
      <p class="mt-2">
        Authorize log access to investigate changes. For comparison estimates, also grant request body and evaluation read access. Paste a copied task into the connected agent.
      </p>
      <DodoRouterWeb.AgentConnect.command base={DodoRouterWeb.Endpoint.url()} />
    </details>
    """
  end

  defp card(assigns) do
    item = assigns.item
    e = item["evidence"]
    trial = item["kind"] == "trial"
    related = Enum.find(assigns.signals, &(&1["id"] == e["related"]))

    assigns =
      assign(assigns,
        e: e,
        trial: trial,
        related: related,
        prompt: prompt(assigns.app.id, item),
        href: String.replace_prefix(item["url"], DodoRouterWeb.Endpoint.url(), "")
      )

    ~H"""
    <article id={"opportunity-"<>@item["id"]} class="p-5 space-y-3 text-sm [overflow-wrap:anywhere]">
      <div class="flex items-center flex-wrap gap-2">
        <span class={[
          "badge badge-sm font-medium",
          if(@trial, do: "badge-primary badge-soft", else: "badge-warning badge-soft")
        ]}>
          {if @trial, do: "Test idea", else: "Observed in production"}
        </span>
        <span class="font-mono text-xs text-base-content/70">{@item["router"]}</span>
      </div>
      <h3 class="text-xl font-semibold tracking-tight">{@item["title"]}</h3>
      <p :if={@related} class="text-base-content/75">
        {@related["reason"]} Check whether these examples reflect the same traffic.
      </p>
      <div :if={@trial} class="rounded-xl bg-base-200/65 p-4">
        <div class="flex flex-wrap items-center gap-2 font-semibold">
          <span>{@e["model"]} {@e["effort"]}</span>
          <.icon name="hero-arrow-right" class="size-4 text-base-content/60" />
          <span class="text-primary">{@e["candidate"]} {@e["next_effort"]}</span>
        </div>
        <p class="mt-1 text-xs text-base-content/70">
          {@e["count"]} {if @e["count"] == 1, do: "example", else: "examples"} available · {if @e[
                                                                                                 "speech"
                                                                                               ],
                                                                                               do:
                                                                                                 "Keep #{@e["speech"]} narration",
                                                                                               else:
                                                                                                 "Text only"}
        </p>
      </div>
      <.bars :if={!@trial} evidence={@e} />
      <p>{@item["reason"]}</p>
      <p class="text-base-content/75">{@item["decision"]}</p>
      <div class="flex flex-wrap gap-2 items-center">
        <.link
          id={action_id(@trial, @first, @mode, @e)}
          navigate={@href}
          class="btn btn-primary btn-sm h-auto min-h-8 py-1.5 whitespace-normal max-w-full"
        >
          {if @trial, do: "Preview #{@e["candidate"]} comparison", else: "Inspect requests"}
          <.icon name="hero-arrow-right" class="size-4" />
        </.link>
        <.link
          :if={@item["impact_call"]}
          class="btn btn-sm"
          navigate={
            ~p"/applications/#{@app.id}/changes/#{@item["impact_call"]["arguments"]["change_id"]}"
          }
        >
          Check recent routing change
        </.link>
        <.link
          :if={@item["trial_id"]}
          navigate={~p"/applications/#{@app.id}/experiments" <> "#opportunity-" <> @item["trial_id"]}
          class="btn btn-sm"
        >
          See a test idea
        </.link>
        <button
          id={"copy-"<>@item["id"]}
          phx-hook="CopyButton"
          data-copy={@prompt}
          class="btn btn-ghost btn-sm"
        >
          <.icon name="hero-clipboard" class="size-4" /> Copy task for agent
        </button>
      </div>
      <p :if={@trial} class="text-xs text-base-content/65">
        Preview is free. Review examples and spending limits before running. Routing stays unchanged.
      </p>
      <details class="text-xs text-base-content/70">
        <summary class="cursor-pointer hover:text-primary">What will my agent do?</summary>
        <p class="mt-2">
          Paste the task into a coding agent connected to DodoRouter. {if @trial,
            do: "It asks for a blind test plan and cost estimate, with no paid run.",
            else: "It asks for a read-only investigation of this change."}
        </p>
        <p class="mt-2 rounded-lg bg-base-200 p-3 leading-relaxed select-all">{@prompt}</p>
        <a
          class="mt-2 inline-block link link-primary"
          href={if @mode == :overview, do: "#connect-opportunity-agent", else: "#agent-access"}
        >
          Connect an agent
        </a>
      </details>
    </article>
    """
  end

  defp action_id(true, true, :overview, _), do: "compare-application"
  defp action_id(true, _, _, e), do: "suggest-" <> e["goal"]
  defp action_id(_, _, _, _), do: nil

  defp bars(assigns) do
    ~H"""
    <div class="space-y-2 rounded-xl bg-base-200/50 p-4">
      <div
        :for={{key, label} <- [{"previous", "Previous 24h"}, {"current", "Last 24h"}]}
        class="grid grid-cols-[5.5rem_1fr_5rem] gap-3 items-center text-xs tabular-nums"
      >
        <span>{label}</span>
        <div class="h-2 overflow-hidden rounded-full bg-base-300/60">
          <div
            class={[
              "h-full rounded-full",
              if(key == "current", do: "bg-primary", else: "bg-base-content/40")
            ]}
            style={"width: #{bar_width(@evidence,key)}%"}
          >
          </div>
        </div>
        <strong class="text-right">{format_value(@evidence[key]["value"], @evidence["unit"])}</strong>
      </div>
    </div>
    """
  end

  defp bar_width(%{"unit" => "percent"} = e, key), do: e[key]["value"]
  defp bar_width(e, key), do: 100 * e[key]["value"] / e["current"]["value"]

  defp format_value(v, "usd"), do: "$" <> :erlang.float_to_binary(v, decimals: 4)
  defp format_value(v, "ms"), do: "#{round(v)} ms"
  defp format_value(v, _), do: "#{Float.round(v, 1)}%"

  defp prompt(id, item) do
    action =
      if item["kind"] == "trial",
        do:
          "Use next_call to estimate the matched blind comparison. Report the examples, trade-offs, expected spend and a decision rule. Stop before saving or running.",
        else:
          "Compare next_call and previous_call. Check impact_call if present. Check traffic mix and identify likely causes with evidence and uncertainties. If trial_id is present, estimate that comparison only if its examples fit. Otherwise propose a test."

    "Use DodoRouter MCP list_opportunities with application_id #{id}. Find #{item["id"]}. If absent, report what changed or which read scopes are missing. Otherwise, #{action} Include the dashboard URL. No paid calls, writes or production changes."
  end
end
