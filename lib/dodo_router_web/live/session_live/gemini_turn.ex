defmodule DodoRouterWeb.SessionLive.GeminiTurn do
  use DodoRouterWeb, :html

  def matches?(%{call_type: "realtime", final_provider: "google", status: status}),
    do: status in ["success", "fallback"]

  def matches?(_log), do: false

  def system_prompt_key(log) do
    if matches?(log), do: {log.request_body, prompt_truncated?(log)}
  end

  attr :id, :string, required: true
  attr :log, :map, required: true

  def system_prompt(assigns) do
    assigns =
      assign(assigns,
        parts: system_prompt_parts(assigns.log.request_body),
        truncated?: prompt_truncated?(assigns.log)
      )

    ~H"""
    <details id={@id} class="system-block group mb-3 rounded-lg border border-base-300">
      <summary class="flex cursor-pointer list-none items-center gap-2 rounded-lg bg-base-200/40 px-3 py-2 text-sm hover:bg-base-200 transition-colors [&::-webkit-details-marker]:hidden">
        <.icon
          name="hero-chevron-right"
          class="size-4 shrink-0 text-base-content/65 transition-transform motion-reduce:transition-none group-open:rotate-90"
        />
        <span class="font-medium">System prompt</span>
        <span :if={is_nil(@parts)} class="text-xs text-base-content/65">Not recorded</span>
        <span :if={@parts == []} class="text-xs text-base-content/65">None supplied in setup</span>
        <span :if={@truncated?} class="text-xs text-base-content/65">Truncated</span>
      </summary>
      <div class="space-y-2 border-t border-base-300 px-3 py-2">
        <p :if={is_nil(@parts)} class="text-sm text-base-content/65">
          System prompt was not recorded for this turn.
        </p>
        <p :if={@parts == []} class="text-sm text-base-content/65">
          No system prompt text was supplied in this setup. A resumed session may use earlier instructions.
        </p>
        <pre
          :for={text <- @parts || []}
          class="whitespace-pre-wrap [overflow-wrap:anywhere] rounded bg-base-200 p-2 text-xs"
        ><span>{text}</span></pre>
      </div>
    </details>
    """
  end

  defp prompt_truncated?(log) do
    "gemini_system_instruction_truncated" in (log.truncation_flags || [])
  end

  defp system_prompt_parts(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"setup" => %{"systemInstruction" => %{"parts" => parts}}}} when is_list(parts) ->
        for %{"text" => text} <- parts, is_binary(text) and text != "", do: text

      {:ok, %{"setup" => setup}} when is_map(setup) and map_size(setup) == 0 ->
        []

      _ ->
        nil
    end
  end

  defp system_prompt_parts(_body), do: nil

  attr :id, :string, required: true
  attr :log, :map, required: true
  attr :show_prompt?, :boolean, required: true
  attr :label, :string, required: true
  attr :href, :string, required: true

  def turn(assigns) do
    body =
      case Jason.decode(assigns.log.response_body || "") do
        {:ok, body} when is_map(body) -> body
        _ -> %{}
      end

    events = body["timeline"] || []
    transcript = body["transcript"] || %{}
    first_audio = Enum.find(events, &(&1["type"] == "first_reply_audio"))

    assigns =
      assign(assigns,
        events: events,
        audio_offset: first_audio && first_audio["offset_ms"],
        transcript: transcript,
        has_transcript?:
          map_size(transcript) > 0 ||
            Enum.any?(events, &(&1["type"] in ["input_transcript", "output_transcript"])),
        interrupted?: body["status"] == "interrupted",
        truncated?: "timeline_truncated" in (assigns.log.truncation_flags || [])
      )

    ~H"""
    <article id={@id} class="border-t border-base-300 py-4">
      <.system_prompt :if={@show_prompt?} id={"#{@id}-system-prompt"} log={@log} />
      <header class="flex flex-wrap items-baseline gap-x-3 gap-y-1">
        <h3 class="text-sm font-semibold">{@label}</h3>
        <span :if={@interrupted?} class="text-xs text-base-content/65">Interrupted</span>
        <a href={@href} class="link text-xs ms-auto">View log</a>
      </header>
      <p :if={!@has_transcript?} class="mt-2 text-sm text-base-content/65">
        No transcript was captured for this turn.
      </p>
      <div :if={@events == []} class="space-y-3 mt-2">
        <.speech
          :for={{side, speaker} <- [{"input", "You"}, {"output", "Gemini"}]}
          :if={is_binary(@transcript[side]) && @transcript[side] != ""}
          speaker={speaker}
          text={@transcript[side]}
        />
        <.stamp id={"log-time-#{@log.id}"} at={@log.inserted_at} label="Turn completed (log time)" />
      </div>
      <ol :if={@events != []} class="mt-2 space-y-3" aria-label="Turn events">
        <li :for={{event, i} <- Enum.with_index(@events)} data-event-type={event["type"]}>
          <.event event={event} id={"#{@id}-event-#{i}"} audio_offset={@audio_offset} />
        </li>
      </ol>
      <p :if={@truncated?} class="mt-2 text-xs text-base-content/65">
        This turn reached the timeline capture limit. Some text or events were omitted.
      </p>
    </article>
    """
  end

  defp event(assigns) do
    assigns = assign(assigns, :at, parse_at(assigns.event["at"]))

    ~H"""
    <%= case @event["type"] do %>
      <% type when type in ["input_transcript", "output_transcript"] -> %>
        <.speech
          speaker={if type == "input_transcript", do: "You", else: "Gemini"}
          text={@event["text"]}
        >
          <.stamp id={@id} at={@at} label="Transcript received" />
        </.speech>
      <% "text_forwarded" -> %>
        <details id={"#{@id}-text"} class="group rounded-lg border border-base-300 bg-base-100">
          <summary class="flex cursor-pointer list-none flex-wrap items-center gap-x-2 gap-y-1 p-3 text-sm hover:bg-base-200/50 [&::-webkit-details-marker]:hidden">
            <.icon
              name="hero-chevron-right"
              class="size-4 shrink-0 text-base-content/65 transition-transform motion-reduce:transition-none group-open:rotate-90"
            />
            <span>Text forwarded to Gemini</span>
            <span class="ms-auto text-xs tabular-nums text-base-content/65">
              {audio_delta(@event["offset_ms"], @audio_offset)}
            </span>
          </summary>
          <div class="space-y-1 border-t border-base-300 p-3">
            <.stamp id={@id} at={@at} label="Forwarded" />
            <div class="font-mono text-xs text-base-content/65">
              {@event["source"]}<span :if={is_boolean(@event["turn_complete"])}> · turnComplete = {to_string(@event["turn_complete"])}</span>
            </div>
            <pre class="whitespace-pre-wrap [overflow-wrap:anywhere] rounded bg-base-200 p-2 text-xs">{@event["text"]}</pre>
          </div>
        </details>
      <% "first_reply_audio" -> %>
        <.stamp id={@id} at={@at} label="First reply audio received" />
      <% "turn_completed" -> %>
        <.stamp id={@id} at={@at} label="Turn completed" />
      <% _ -> %>
    <% end %>
    """
  end

  attr :speaker, :string, required: true
  attr :text, :string, required: true
  slot :inner_block

  defp speech(assigns) do
    ~H"""
    <div class={["flex flex-col gap-1", if(@speaker == "You", do: "items-end", else: "items-start")]}>
      <span class="text-xs font-medium text-base-content/70">{@speaker}</span>
      <p class={[
        "max-w-[94%] whitespace-pre-wrap [overflow-wrap:anywhere] rounded-xl px-3 py-2 text-sm",
        if(@speaker == "You", do: "rounded-br-sm bg-primary/10", else: "rounded-bl-sm bg-base-200")
      ]}>
        {@text}
      </p>
      {render_slot(@inner_block)}
    </div>
    """
  end

  defp stamp(assigns) do
    ~H"""
    <p class="flex flex-wrap items-baseline gap-x-2 text-xs tabular-nums text-base-content/65">
      <.local_time id={@id} datetime={@at} format="time_ms" />
      <span>{@label}</span>
    </p>
    """
  end

  defp parse_at(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, at, _} -> at
      _ -> nil
    end
  end

  defp parse_at(_), do: nil

  defp audio_delta(offset, audio) when is_integer(offset) and is_integer(audio) do
    cond do
      audio > offset -> "#{audio - offset} ms before first reply audio"
      audio < offset -> "#{offset - audio} ms after first reply audio"
      true -> "Same millisecond as first reply audio"
    end
  end

  defp audio_delta(_offset, _audio), do: nil
end
