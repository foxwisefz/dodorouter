defmodule DodoRouterWeb.EvalLive.Index do
  use DodoRouterWeb, :live_view

  alias DodoRouter.Evaluations

  @impl true
  def mount(_params, _session, socket) do
    evaluations = Evaluations.list_evaluations(socket.assigns.current_user)

    {:ok,
     socket
     |> assign(:page_title, "Evaluations")
     |> assign(:empty?, evaluations == [])
     |> assign(:agent_base, DodoRouterWeb.Endpoint.url())
     |> stream(:evaluations, evaluations)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="mx-auto max-w-6xl space-y-6">
        <div>
          <.link navigate={~p"/experiments"} class="text-sm text-primary">
            <.icon name="hero-arrow-left" class="size-4" /> Experiments
          </.link>
          <h1 class="text-3xl font-semibold tracking-tight">Compare models</h1>
          <p class="mt-1 text-base-content/55">
            Reusable, judge-scored tests created from production requests.
          </p>
        </div>

        <div id="evaluations" phx-update="stream" class="grid gap-4 md:grid-cols-2 xl:grid-cols-3">
          <div
            id="evals-empty"
            class="hidden only:block col-span-full rounded-2xl border border-base-300 bg-base-100 p-8"
          >
            <h2 class="text-xl font-semibold">Which model fits your workload?</h2>
            <p class="mt-2">
              Start with a production request or a recording. Compare quality, cost and latency against the model you use today.
            </p>
            <div class="mt-5 flex gap-3">
              <.link navigate={~p"/logs"} class="btn btn-primary">Choose a request</.link>
              <.link navigate={~p"/recordings"} class="btn">Choose a recording</.link>
            </div>
            <p class="mt-3 text-sm">
              Open Evaluations on a request to create a test. You choose the judge before running a paid benchmark.
            </p>
            <div class="mt-6 rounded-xl bg-base-200 p-4 text-sm tabular-nums">
              <h3 class="font-medium">Example comparison · illustrative list prices per request</h3>
              <p class="mt-2">Current model · 94/100 · $0.042 · 2.1s</p>
              <p>Candidate · 93/100 · $0.011 · 1.4s</p>
            </div>
          </div>
          <.link
            :for={{id, evaluation} <- @streams.evaluations}
            id={id}
            navigate={~p"/evals/#{evaluation.id}"}
            class="group rounded-2xl border border-base-300/60 bg-base-100 p-5 shadow-sm transition hover:-translate-y-0.5 hover:border-primary/40 hover:shadow-lg"
          >
            <div class="flex items-start justify-between gap-3">
              <h2 class="font-semibold group-hover:text-primary">{evaluation.name}</h2>
              <span class="rounded-full bg-base-200 px-2 py-1 text-xs">
                {evaluation.run_count} runs
              </span>
            </div>
            <p class="mt-3 line-clamp-2 text-sm text-base-content/55">{evaluation.criteria}</p>
            <div class="mt-5 flex items-center justify-between text-xs text-base-content/45">
              <span class="font-mono">{evaluation.request_log.final_model}</span>
              <span>Judge: {evaluation.judge_model}</span>
            </div>
          </.link>
        </div>

        <div
          :if={@nav_routers != []}
          id="agent-access"
          class="rounded-2xl border border-base-300/60 bg-base-100 p-5"
        >
          <h2 class="font-semibold">Run evals from your coding agent</h2>
          <p class="mt-1 max-w-2xl text-sm text-base-content/55">
            Connect your agent with this one command and approve it in the browser. It reads back
            the whole workflow — find a real request, replay it on other models, score the answers
            — so it can compare quality against price without you in the loop.
          </p>

          <DodoRouterWeb.AgentConnect.command base={@agent_base} />

          <p class="mt-3 text-xs text-base-content/45">
            No key to paste — it registers itself and you decide what it may read.
            <.link navigate={~p"/agent-activity"} class="text-primary hover:underline">
              See what connected agents have done
            </.link>
          </p>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
