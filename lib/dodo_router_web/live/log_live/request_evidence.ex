defmodule DodoRouterWeb.LogLive.RequestEvidence do
  use DodoRouterWeb, :html
  alias DodoRouter.Logs.RequestComparison

  attr :voice, :map, required: true

  def voice_diagnostics(assigns) do
    ~H"""
    <section
      id="voice-diagnostics"
      class={[
        "mx-4 mt-4 space-y-2 rounded-xl border p-4 text-sm",
        if(@voice.outcome in ["error", "timeout"],
          do: "border-error/30 bg-error/5",
          else: "border-base-300 bg-base-200/40"
        )
      ]}
    >
      <div class="flex flex-wrap items-center gap-2">
        <.icon name="hero-signal" class="size-4" />
        <h3 class="mr-auto font-semibold">{voice_title(@voice)}</h3>
        <span :if={@voice.usage} class="text-xs font-medium text-base-content/70">
          {case @voice.usage do
            "final" -> "Usage finalized"
            "provisional" -> "Provisional usage"
            "unavailable" -> "Usage unavailable"
          end}
        </span>
      </div>
      <div :for={failure <- @voice.failures} class="space-y-2 border-t border-base-content/10 pt-2">
        <div class="flex flex-wrap items-center gap-x-2 gap-y-1">
          <span class="text-xs text-base-content/65">Attempt {failure["attempt"]}</span>
          <span class="font-medium">{voice_stage(failure["stage"])}</span>
          <span>· {voice_reason(failure)}</span>
          <code :if={failure["http_status"]}>HTTP {failure["http_status"]}</code>
          <code :if={failure["close_code"]}>WebSocket {failure["close_code"]}</code>
        </div>
        <p :if={credits_exhausted?(failure)} class="text-sm text-base-content/80">
          Ask the billing owner to add credits to the OpenAI API organization for this connection.
          Wait for the balance to update before retrying.
        </p>
        <dl class="flex flex-wrap gap-x-6 gap-y-2 empty:hidden">
          <div :for={{label, value} <- provider_fields(failure)} class="min-w-0">
            <dt class="text-xs text-base-content/65">{label}</dt>
            <dd class="break-all font-mono text-xs">{value}</dd>
          </div>
        </dl>
      </div>
      <p
        :if={@voice.outcome in ["error", "timeout", "unconfirmed"] and @voice.usage == "final"}
        class="text-xs text-base-content/70"
      >
        The provider reported final usage. Check playback before retrying any unfinished audio.
      </p>
    </section>
    """
  end

  defp credits_exhausted?(failure) do
    failure["provider_code_state"] == "reported" and
      failure["provider_code"] == "credit_balance_exhausted"
  end

  defp voice_reason(failure) do
    if credits_exhausted?(failure),
      do: "OpenAI credit balance exhausted",
      else: failure["reason"] |> String.replace("_", " ") |> String.capitalize()
  end

  defp provider_fields(failure) do
    code =
      case failure["provider_code_state"] do
        "legacy" -> {"Code, type or status (older log)", failure["provider_code"]}
        "absent" -> {"Code", "Not supplied"}
        "unlisted" -> {"Code", "Withheld"}
        _ -> {"Code", failure["provider_code"]}
      end

    [
      {"Parameter", failure["provider_param"]},
      code,
      {"Type", failure["provider_type"]},
      {"Status", failure["provider_status"]}
    ]
    |> Enum.reject(fn {_, value} -> is_nil(value) end)
  end

  defp voice_title(%{outcome: "error", failures: failures}) do
    case List.last(failures) do
      %{"stage" => "shutdown"} -> "Voice shutdown failed"
      %{"stage" => "active_session"} -> "Conversation failed"
      _ -> "Voice setup failed"
    end
  end

  defp voice_title(%{outcome: "timeout"}), do: "Voice shutdown timed out"
  defp voice_title(%{outcome: "unconfirmed"}), do: "Conversation end unconfirmed"
  defp voice_title(%{outcome: "cancelled"}), do: "Conversation cancelled"
  defp voice_title(%{outcome: "completed"}), do: "Provider confirmed completion"
  defp voice_title(_), do: "Connected after retry"

  defp voice_stage("connect"), do: "Provider connection"
  defp voice_stage("upgrade"), do: "WebSocket upgrade"
  defp voice_stage("setup_write"), do: "Sending setup"
  defp voice_stage("provider_ack"), do: "Waiting for setup confirmation"
  defp voice_stage("active_session"), do: "Active session"
  defp voice_stage("shutdown"), do: "Shutdown"

  attr :log, :map, required: true
  attr :index, :integer, required: true

  def comparison(assigns) do
    steps = assigns.log.attempted_steps || []
    attempt = Enum.at(steps, assigns.index, %{})

    assigns =
      assign(assigns,
        steps: steps,
        sections: RequestComparison.compare(assigns.log, attempt)
      )

    ~H"""
    <section id="request-comparison" class="space-y-4 rounded-xl border border-base-300 p-4">
      <div class="flex flex-wrap items-center gap-2">
        <h3 class="mr-auto text-sm font-semibold">Compare requests</h3>
        <button
          :for={{step, i} <- Enum.with_index(@steps)}
          id={"compare-attempt-#{i}"}
          class={["btn btn-xs", if(i == @index, do: "btn-primary", else: "btn-ghost")]}
          phx-click="compare_attempt"
          phx-value-index={i}
        >
          {i + 1} · {step["provider"]} / {step["model"]}
        </button>
      </div>
      <p class="text-xs text-base-content/70">
        The saved request body starts after input normalization. Raw client bytes are unavailable.
        Separate field records below can show earlier changes. Format conversions can move a value to a different path.
      </p>
      <div :for={section <- @sections} class="space-y-2">
        <div class="evidence-pair">
          <article
            :for={{capture, side} <- [{section.left, "baseline"}, {section.right, "outbound"}]}
            id={"#{side}-#{section.kind}"}
            class="min-w-0"
          >
            <h4 class="text-xs font-medium mb-2">
              {if side == "baseline",
                do: if(section.kind == "body", do: "Normalized request", else: "Client"),
                else: "Outbound"} {section.kind}
            </h4>
            <%= if capture do %>
              <p
                :if={capture.truncated? || capture.redacted?}
                class="mb-1 text-xs font-medium text-warning"
              >
                Partial evidence {if capture.truncated?, do: "· truncated"} {if capture.redacted?,
                  do: "· redacted"}
              </p>
              <pre class="evidence-json"><code>{capture.json}</code></pre>
            <% else %>
              <p class="bg-base-200 rounded-lg p-3 text-xs">Unavailable · no readable capture</p>
            <% end %>
          </article>
        </div>
        <div
          id={if section.kind == "body", do: "field-diff", else: "header-diff"}
          class="divide-y divide-base-300 text-xs"
        >
          <p :if={is_nil(section.left) || is_nil(section.right)} class="py-2 text-base-content/60">
            Both captures are required for a comparison.
          </p>
          <p
            :if={section.left && section.right && section.rows == []}
            class="py-2 text-base-content/60"
          >
            No differences in the visible values.
          </p>
          <div :for={row <- section.rows} class="space-y-2 py-3">
            <div class="flex gap-2 items-baseline">
              <span class="badge badge-sm">{row.label}</span>
              <code class="font-semibold break-all">{row.path}</code>
            </div>
            <div class="evidence-pair">
              <code class="whitespace-pre-wrap break-all rounded-md bg-base-200 p-2">
                {row.before}
              </code>
              <code class="whitespace-pre-wrap break-all rounded-md bg-primary/5 p-2">
                {row.after}
              </code>
            </div>
            <p :if={row.impact} class="text-base-content/70">{row.impact}</p>
          </div>
          <p :if={section.more?} class="py-2">
            Showing the first 200 differences. Review the captures above for the remaining fields.
          </p>
        </div>
      </div>
    </section>
    """
  end

  attr :log, :map, required: true

  def waterfall(assigns) do
    steps = assigns.log.attempted_steps

    timed? =
      Enum.all?(steps, fn step ->
        is_integer(step["started_at_ms"]) and is_integer(step["finished_at_ms"]) and
          step["finished_at_ms"] >= step["started_at_ms"]
      end)

    start = if timed?, do: Enum.min(Enum.map(steps, & &1["started_at_ms"]))

    attempts =
      Enum.with_index(steps, fn step, index ->
        {offset, duration} =
          if timed? do
            {step["started_at_ms"] - start, step["finished_at_ms"] - step["started_at_ms"]}
          else
            {0,
             if(is_integer(step["latency_ms"]) and step["latency_ms"] >= 0,
               do: step["latency_ms"]
             )}
          end

        %{step: step, index: index, offset: offset, duration: duration}
      end)

    span = attempts |> Enum.map(&(&1.offset + (&1.duration || 0))) |> Enum.max()
    assigns = assign(assigns, attempts: attempts, span: span, timed?: timed?)

    ~H"""
    <nav id="route-overview" class="mb-6 rounded-xl border border-base-300 p-4 space-y-2 text-xs">
      <div class="flex items-baseline justify-between gap-2">
        <a href="#trace-node-client-request" class="font-semibold hover:underline">Client request</a>
        <span class="tabular-nums text-base-content/70">
          <%= cond do %>
            <% @timed? -> %>
              Attempt window · {format_ms(@span)}
            <% @span > 0 -> %>
              Duration only · start times unavailable
            <% true -> %>
              Timing unavailable
          <% end %>
        </span>
      </div>
      <a
        :for={a <- @attempts}
        href={"#trace-node-attempt-#{a.index}"}
        class="evidence-attempt group rounded-md hover:bg-base-200"
      >
        <span class="min-w-0">
          <span class="block truncate font-medium">
            {a.index + 1} · {a.step["provider"]} / {a.step["model"]}
          </span>
          <span class={[
            "block truncate",
            if(a.step["status"] == "error", do: "text-error", else: "text-base-content/60")
          ]}>
            {a.step["http_status"]} {a.step["error"] || a.step["status"]}
          </span>
        </span>
        <span class="relative h-2 rounded-full bg-base-200">
          <span
            :if={is_integer(a.duration) and a.duration >= 0 and @span > 0}
            id={"waterfall-#{a.index}"}
            data-duration={a.duration}
            data-offset={if @timed?, do: a.offset}
            class={[
              "absolute inset-y-0 rounded-full",
              if(a.step["status"] == "error", do: "bg-error", else: "bg-primary")
            ]}
            style={"left: #{100 * a.offset / @span}%; width: #{100 * a.duration / @span}%"}
          >
          </span>
        </span>
        <span class="text-right tabular-nums">
          {if is_integer(a.duration), do: format_ms(a.duration), else: "—"}
          <span :if={@timed?} class="block text-base-content/60">at +{format_ms(a.offset)}</span>
        </span>
      </a>
      <div class="flex flex-wrap gap-3 border-t border-base-300 pt-3 tabular-nums">
        <a href="#trace-node-client-response" class="font-semibold hover:underline">
          Client response · {@log.http_status}
        </a>
        <span :if={@log.latency_ms}>Total {format_ms(@log.latency_ms)}</span>
        <span :if={is_integer(@log.upload_ms) and @log.upload_ms > 0}>
          Upload {format_ms(@log.upload_ms)}
        </span>
        <span :if={
          is_integer(@log.ttfb_ms) and is_integer(@log.upload_ms) and @log.upload_ms > 0 and
            @log.ttfb_ms >= @log.upload_ms
        }>
          Wait {format_ms(@log.ttfb_ms - @log.upload_ms)}
        </span>
        <span :if={@log.ttfb_ms}>First byte {format_ms(@log.ttfb_ms)}</span>
        <span :if={@log.provider_processing_ms}>
          Provider processing {format_ms(@log.provider_processing_ms)}
        </span>
      </div>
      <p class="text-base-content/60">
        <span :if={@timed?}>
          Offsets start at the earliest attempt. Gaps reflect elapsed time between attempts.
        </span>
        <span :if={@log.ttfb_ms}>First byte includes upload time.</span>
      </p>
    </nav>
    """
  end
end
