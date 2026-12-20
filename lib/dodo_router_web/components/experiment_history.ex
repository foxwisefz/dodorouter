defmodule DodoRouterWeb.ExperimentHistory do
  use DodoRouterWeb, :html
  import Phoenix.LiveView, only: [stream: 4]

  @size 20
  def load(socket, scope, app, params) do
    page =
      case params["page"] do
        value when is_binary(value) and byte_size(value) <= 6 ->
          case Integer.parse(value) do
            {n, ""} when n > 0 -> n
            _ -> 1
          end

        _ ->
          1
      end

    ids = Enum.map(app.routers, & &1.id)

    rows =
      DodoRouter.Applications.ExperimentHistory.list(scope, ids, (page - 1) * @size, @size + 1)

    entries =
      rows
      |> Enum.take(@size)
      |> Enum.map(fn row ->
        {label, link} =
          case row.kind do
            "rubric" ->
              {"Scored comparison", ~p"/evals/#{row.id}?application_id=#{app.id}"}

            "comparison" ->
              {"Experience", ~p"/experiments/pipelines/#{row.id}?application_id=#{app.id}"}

            "replay" ->
              {"Replay", ~p"/experiments/#{row.id}?application_id=#{app.id}"}
          end

        summary =
          if row.result, do: DodoRouterWeb.ExperimentLive.highlight(row).summary, else: row.state

        %{
          id: row.kind <> "-" <> row.id,
          name: row.name,
          at: row.inserted_at,
          summary: summary,
          label: label,
          link: link
        }
      end)

    socket
    |> assign(history_page: page, history_more: length(rows) > @size)
    |> stream(:history, entries, reset: true)
  end

  def history(assigns) do
    ~H"""
    <section class="space-y-4">
      <h2 class="text-lg font-semibold">Experiment history</h2>
      <div id="app-studies" phx-update="stream" class="divide-y divide-base-300">
        <p class="hidden only:block py-5 text-base-content/65" id="history-empty">
          {if @page == 1,
            do: "Your comparisons and replays will appear here.",
            else: "No older experiments."}
        </p>
        <.link
          :for={{dom, s} <- @history}
          id={dom}
          navigate={s.link}
          class="group flex items-center gap-4 py-4 hover:text-primary"
        >
          <div class="min-w-0 grow">
            <p class="font-semibold truncate">{s.name}</p>
            <p class="text-sm text-base-content/60">
              {s.label} · <.local_time id={dom <> "-date"} datetime={s.at} format="datetime" />
            </p>
          </div>
          <span class="text-sm capitalize tabular-nums">{s.summary}</span>
          <.icon name="hero-chevron-right" class="size-4 opacity-50 group-hover:opacity-100" />
        </.link>
      </div>
      <div class="flex gap-3">
        <.link
          :if={@page > 1}
          patch={~p"/applications/#{@app.id}/experiments?page=#{@page - 1}"}
          class="btn btn-sm"
        >
          Newer
        </.link>
        <.link
          :if={@more}
          patch={~p"/applications/#{@app.id}/experiments?page=#{@page + 1}"}
          class="btn btn-sm"
        >
          Older
        </.link>
      </div>
      <details id="agent-access" class="rounded-xl border border-base-300 p-4 text-sm">
        <summary class="cursor-pointer font-medium">Run experiments with a coding agent</summary>
        <p class="my-3">
          Run this command and approve access in your browser. Your agent can compare models on real requests and report quality and cost.
        </p>
        <DodoRouterWeb.AgentConnect.command base={DodoRouterWeb.Endpoint.url()} />
        <.link navigate={~p"/agent-activity"} class="link link-primary">Review agent activity</.link>
      </details>
    </section>
    """
  end
end
