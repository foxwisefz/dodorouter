defmodule DodoRouterWeb.SessionLive.VoiceDetails do
  use DodoRouterWeb, :html

  alias DodoRouterWeb.SessionLive.GeminiTurn

  def turn_index(logs, offset, previous \\ []) do
    # A completed Gemini turn's outcome is immutable. Reuse it on live appends
    # and page changes instead of repeatedly decoding the saved transcripts.
    outcomes = Map.new(previous, &{&1.id, &1.interrupted?})

    for {log, index} <- Enum.with_index(logs, offset + 1), GeminiTurn.matches?(log) do
      interrupted? = Map.get_lazy(outcomes, log.id, fn -> interrupted?(log.response_body) end)
      %{id: log.id, index: index, interrupted?: interrupted?}
    end
  end

  defp interrupted?(body) when is_binary(body) do
    match?({:ok, %{"status" => "interrupted"}}, Jason.decode(body))
  end

  defp interrupted?(_), do: false

  attr :stats, :map, required: true
  attr :turns, :list, required: true
  attr :latency_percentiles, :map, default: nil

  def panel(assigns) do
    stats = assigns.stats

    assigns =
      assign(assigns,
        input_share: input_share(stats),
        list_cost: list_cost(stats.total_cost_usd, stats.total_list_cost_usd),
        measured_latency?:
          stats.request_count > stats.gemini_turn_count &&
            is_number(assigns.latency_percentiles[:p95])
      )

    ~H"""
    <section class="voice-details-card" aria-labelledby="voice-details-title">
      <h2 id="voice-details-title">Session details</h2>
      <div id="session-tokens" class="voice-token-meter">
        <div class="voice-detail-label">Reported tokens</div>
        <div class={["voice-token-total", is_nil(@stats.total_tokens) && "voice-unavailable"]}>
          {number_or_unknown(@stats.total_tokens)}
        </div>
        <.coverage count={@stats.token_request_count} total={@stats.request_count} />
        <div :if={!is_nil(@input_share)} id="session-token-split">
          <div class="voice-token-bar" aria-hidden="true">
            <span style={"width: #{@input_share}%"}></span>
          </div>
          <dl class="voice-token-legend">
            <div>
              <dt><span class="voice-token-swatch" aria-hidden="true"></span>Input</dt>
              <dd>{number_or_unknown(@stats.prompt_tokens)}</dd>
            </div>
            <div>
              <dt><span class="voice-token-swatch voice-output" aria-hidden="true"></span>Output</dt>
              <dd>{number_or_unknown(@stats.completion_tokens)}</dd>
            </div>
          </dl>
        </div>
      </div>
      <dl class="voice-detail-list">
        <div id="session-cost">
          <dt>Estimated cost</dt>
          <dd class={is_nil(@stats.total_cost_usd) && "voice-unavailable"}>
            {if @stats.total_cost_usd, do: format_usd(@stats.total_cost_usd), else: "Unavailable"}
          </dd>
          <dd :if={@list_cost} class="voice-detail-note">~{format_usd(@list_cost)} at API rates</dd>
          <dd
            :if={@stats.cost_request_count > 0 && @stats.cost_request_count < @stats.request_count}
            class="voice-detail-note"
          >
            <.coverage count={@stats.cost_request_count} total={@stats.request_count} />
          </dd>
        </div>
        <div id="session-success">
          <dt>Successful requests</dt>
          <dd>
            {number_or_unknown(@stats.successful_requests)} of {number_or_unknown(
              @stats.request_count
            )}
          </dd>
        </div>
        <div :if={@measured_latency?} id="session-latency">
          <dt>Request latency · p95</dt>
          <dd>{number_or_unknown(@latency_percentiles.p95)} ms</dd>
          <dd class="voice-detail-note">
            p50 {number_or_unknown(@latency_percentiles.p50)} ms<span :if={@stats.request_count > 100}> · first 100 requests</span>
          </dd>
        </div>
      </dl>
    </section>
    <nav
      :if={@turns != []}
      id="turn-index"
      class="voice-details-card"
      aria-labelledby="turn-index-title"
    >
      <h2 id="turn-index-title">Jump to turn</h2>
      <span
        id="turn-index-position"
        hidden
        phx-hook="VoiceTurnIndex"
        phx-update="ignore"
        data-count={length(@turns)}
      >
      </span>
      <div class="voice-turn-index-grid">
        <a
          :for={turn <- @turns}
          href={"#turn-#{turn.id}"}
          phx-mounted={JS.ignore_attributes("aria-current")}
          class={["voice-turn-anchor", turn.interrupted? && "voice-turn-interrupted"]}
          aria-label={"Turn #{turn.index}" <> if(turn.interrupted?, do: ", interrupted", else: "")}
        >
          {turn.index}
        </a>
      </div>
      <p :if={Enum.any?(@turns, & &1.interrupted?)} class="voice-index-key">
        <span class="voice-interruption-marker" aria-hidden="true"></span> Interrupted
      </p>
    </nav>
    """
  end

  defp coverage(assigns) do
    ~H"""
    <span :if={@count > 0 && @count < @total} class="voice-details-coverage">
      Reported for {@count} of {@total} requests
    </span>
    """
  end

  defp input_share(%{
         total_tokens: total,
         prompt_tokens: input,
         completion_tokens: output,
         request_count: count,
         token_request_count: count,
         split_token_request_count: count
       })
       when is_integer(input) and is_integer(output) and input >= 0 and output >= 0 and
              total > 0 and input + output == total,
       do: Float.round(100 * input / total, 2)

  defp input_share(_), do: nil

  defp list_cost(_, nil), do: nil
  defp list_cost(nil, list), do: list
  defp list_cost(billed, list), do: if(Decimal.gt?(list, billed), do: list)

  defp number_or_unknown(n) when is_integer(n),
    do: Integer.to_string(n) |> String.replace(~r/\B(?=(\d{3})+(?!\d))/, ",")

  defp number_or_unknown(_), do: "Unavailable"
end
