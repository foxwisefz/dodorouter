defmodule DodoRouterWeb.SessionLive.GeminiTurn do
  use DodoRouterWeb, :html

  def matches?(%{call_type: "realtime", final_provider: provider, status: status})
      when provider in ["google", "openai"],
      do: status in ["success", "fallback"]

  def matches?(_log), do: false

  def label(%{final_provider: "openai"}), do: "OpenAI Realtime turn"
  def label(_), do: "Gemini Live turn"

  def system_prompt_key(log) do
    if matches?(log) do
      parts = system_prompt_parts(log.request_body)
      if log.final_provider == "google" or not is_nil(parts), do: {parts, prompt_truncated?(log)}
    end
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
    <details id={@id} class="system-block voice-prompt group">
      <summary class="voice-prompt-summary">
        <span class="voice-prompt-icon" aria-hidden="true">
          <.icon name="hero-document-text" class="size-4" />
        </span>
        <span class="font-semibold">System prompt</span>
        <span :if={is_nil(@parts)} class="voice-prompt-note">Not recorded</span>
        <span :if={@parts == []} class="voice-prompt-note">None supplied in setup</span>
        <span :if={@truncated?} class="voice-prompt-note">Truncated</span>
        <.icon name="hero-chevron-right" class="voice-chevron ms-auto size-3.5 shrink-0" />
      </summary>
      <div class="voice-prompt-content space-y-2 border-t border-base-300 p-3">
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

  attr :log, :map, required: true
  attr :body, :map, default: nil

  def audio_clips(assigns) do
    body = assigns.body || response(assigns.log)

    clips =
      for {side, label} <- [
            {"input", "Microphone"},
            {"output",
             cond do
               assigns.log.call_type == "speech" -> "Synthesized speech"
               assigns.log.final_provider == "openai" -> "OpenAI"
               true -> "Gemini"
             end}
          ],
          status = get_in(body, ["audio_capture", side]),
          status in ["saved", "partial", "unavailable"],
          do: {side, label, status}

    assigns =
      assign(assigns,
        clips: clips,
        failed?: "gemini_audio_unavailable" in (assigns.log.truncation_flags || [])
      )

    ~H"""
    <p :if={@failed?} class="text-xs text-base-content/70">Audio could not be saved.</p>
    <div :if={@clips != []} class="flex flex-wrap gap-3 py-2">
      <div
        :for={{side, label, status} <- @clips}
        class="min-w-0 flex-[1_1_16rem] rounded-xl bg-base-200 p-3"
      >
        <div class="flex items-center gap-2 text-xs font-semibold">
          <.icon name="hero-speaker-wave" class="size-4" /> {label}
          <span :if={status != "saved"} class="font-normal text-base-content/70">
            {if status == "partial", do: "Partial recording", else: "Recording unavailable"}
          </span>
        </div>
        <audio
          :if={status != "unavailable"}
          controls
          preload="none"
          class="mt-2 h-9 w-full"
          aria-label={"#{label} recording"}
          src={~p"/logs/#{@log.id}/audio/#{side}"}
        >
        </audio>
      </div>
    </div>
    """
  end

  defp response(log) do
    case Jason.decode(log.response_body || "") do
      {:ok, body} when is_map(body) -> body
      _ -> %{}
    end
  end

  defp prompt_truncated?(log) do
    "gemini_system_instruction_truncated" in (log.truncation_flags || [])
  end

  defp system_prompt_parts(body) when is_binary(body) do
    case Jason.decode(body) do
      {:ok, %{"setup" => %{"systemInstruction" => %{"parts" => parts}}}} when is_list(parts) ->
        for %{"text" => text} <- parts, is_binary(text) and text != "", do: text

      {:ok, %{"setup" => setup}}
      when is_map(setup) and not is_map_key(setup, "systemInstruction") ->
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
  attr :events_href, :string, required: true

  def turn(assigns) do
    body = response(assigns.log)

    assistant = if assigns.log.final_provider == "openai", do: "OpenAI", else: "Gemini"
    events = body["timeline"] || []
    transcript = body["transcript"] || %{}
    flags = assigns.log.truncation_flags || []
    clipped? = "timeline_truncated" in flags
    first_audio = Enum.find(events, &(&1["type"] == "first_reply_audio"))

    assigns =
      assign(assigns,
        body: body,
        assistant: assistant,
        event_groups: group_events(events),
        audio_offset: first_audio && first_audio["offset_ms"],
        transcript: transcript,
        untimed: if(clipped?, do: untimed_remainder(events, transcript, assistant), else: []),
        has_transcript?:
          Enum.any?(transcript, fn {_side, text} -> is_binary(text) && text != "" end) ||
            Enum.any?(events, &(&1["type"] in ["input_transcript", "output_transcript"])),
        interrupted?: body["status"] == "interrupted",
        truncated?: clipped?
      )

    ~H"""
    <article
      id={@id}
      data-request-id={@log.request_id}
      class="voice-turn"
      tabindex="-1"
      aria-labelledby={"#{@id}-title"}
    >
      <.system_prompt :if={@show_prompt?} id={"#{@id}-system-prompt"} log={@log} />
      <header class="voice-turn-header">
        <h3 id={"#{@id}-title"}>{@label}</h3>
        <span :if={@interrupted?} class="voice-interrupted">
          <.icon name="hero-pause-solid" class="size-3" /> Interrupted
        </span>
        <span aria-hidden="true" class="voice-turn-rule"></span>
        <a
          :for={{view, href} <- [{"conversation", @href}, {"events", @events_href}]}
          href={href}
          data-log-view={view}
          class="voice-log-link"
          aria-label={"View log for #{@label}"}
        >
          View log <.icon name="hero-arrow-up-right" class="size-3" />
        </a>
      </header>

      <.audio_clips log={@log} body={@body} />
      <p :if={!@has_transcript?} class="voice-empty">No transcript was captured for this turn.</p>
      <%= if @event_groups == [] do %>
        <div class="voice-legacy">
          <.speech_row
            :for={{side, speaker} <- [{"input", "You"}, {"output", @assistant}]}
            :if={is_binary(@transcript[side]) && @transcript[side] != ""}
            speaker={speaker}
          >
            <span class="voice-words">{@transcript[side]}</span>
          </.speech_row>
          <.stamp
            id={"log-time-#{@log.id}"}
            at={@log.inserted_at}
            label="Turn completed (log time)"
          />
        </div>
      <% else %>
        <ol
          class={["voice-event-list", !@has_transcript? && "voice-audio-only"]}
          aria-label="Turn events"
        >
          <.event_group
            :for={items <- @event_groups}
            items={items}
            assistant={@assistant}
            turn_id={@id}
            audio_offset={@audio_offset}
          />
        </ol>
      <% end %>
      <p :if={@truncated?} class="voice-capture-note">
        <.icon name="hero-information-circle" class="size-4 shrink-0" />
        This turn reached the timeline capture limit. Some text or events were omitted.
      </p>
      <div :if={@untimed != []} data-untimed-transcript class="voice-legacy">
        <p class="voice-empty">Additional transcript · timing unavailable</p>
        <.speech_row :for={{speaker, text} <- @untimed} speaker={speaker}>
          <span class="voice-words">{text}</span>
        </.speech_row>
      </div>
    </article>
    """
  end

  # Adjacent fragments share a reading row. Keeping their indices lets the
  # same markup reveal every timestamp when the reader switches to events.
  defp group_events(events) do
    events
    |> Enum.with_index()
    |> Enum.chunk_by(fn
      {%{"type" => type}, _} when type in ["input_transcript", "output_transcript"] -> type
      {_, index} -> index
    end)
    |> join_across_audio()
  end

  # First audio is a timing observation, not a speaker change. Keep it inline
  # only when it interrupts a transcript, so standalone markers stay visible.
  defp join_across_audio([
         [{%{"type" => type}, _} | _] = left,
         [{%{"type" => "first_reply_audio"}, _}] = marker,
         [{%{"type" => type}, _} | _] = right
         | rest
       ])
       when type in ["input_transcript", "output_transcript"] do
    join_across_audio([left ++ marker ++ right | rest])
  end

  defp join_across_audio([group | rest]), do: [group | join_across_audio(rest)]
  defp join_across_audio([]), do: []

  defp untimed_remainder([], _transcript, _assistant), do: []

  defp untimed_remainder(events, transcript, assistant) do
    timed = Enum.group_by(events, & &1["type"], & &1["text"])

    for {side, speaker} <- [{"input", "You"}, {"output", assistant}],
        full = transcript[side],
        is_binary(full) and full != "",
        captured = Enum.join(Map.get(timed, side <> "_transcript", [])),
        tail = String.replace_prefix(full, captured, ""),
        tail != "",
        do: {speaker, tail}
  end

  defp event_group(%{items: [{%{"type" => type}, _} | _]} = assigns)
       when type in ["input_transcript", "output_transcript"] do
    assigns =
      assign(
        assigns,
        :speaker,
        if(type == "input_transcript", do: "You", else: assigns.assistant)
      )

    ~H"""
    <li class="voice-speech-item">
      <.speech_row speaker={@speaker}>
        <.fragment :for={{event, i} <- @items} event={event} id={"#{@turn_id}-event-#{i}"} />
      </.speech_row>
    </li>
    """
  end

  defp event_group(%{items: [{event, index}]} = assigns) do
    assigns =
      assign(assigns,
        event: event,
        id: "#{assigns.turn_id}-event-#{index}",
        at: parse_at(event["at"])
      )

    ~H"""
    <%= case @event["type"] do %>
      <% "text_forwarded" -> %>
        <li class="voice-context-item" data-event-type="text_forwarded">
          <details class="voice-context" id={"#{@id}-text"}>
            <summary>
              <span class="voice-context-icon" aria-hidden="true">
                <.icon name="hero-document-arrow-up" class="size-4" />
              </span>
              <span class="voice-context-title">Text forwarded to {@assistant}</span>
              <span :if={audio_delta(@event["offset_ms"], @audio_offset)} class="voice-context-delta">
                {audio_delta(@event["offset_ms"], @audio_offset)}
              </span>
              <span class="voice-context-preview">{context_excerpt(@event["text"])}</span>
              <.icon name="hero-chevron-right" class="voice-chevron size-3.5" />
              <.stamp id={@id} at={@at} offset={@event["offset_ms"]} label="Forwarded" />
            </summary>
            <div class="voice-context-content">
              <div class="voice-source">
                {@event["source"]}<span :if={is_boolean(@event["turn_complete"])}> · turnComplete = {to_string(@event["turn_complete"])}</span>
              </div>
              <pre><span>{@event["text"]}</span></pre>
            </div>
          </details>
        </li>
      <% type when type in ["tool_call", "tool_response", "tool_call_cancellation"] -> %>
        <li class="voice-context-item" data-event-type={type}>
          <details class="voice-context" id={"#{@id}-tool"}>
            <summary>
              <span class="voice-context-icon" aria-hidden="true">
                <.icon name="hero-wrench" class="size-4" />
              </span>
              <span class="voice-context-title">{tool_label(type)}</span>
              <span class="truncate font-mono">
                {Enum.find([@event["name"], @event["id"]], &is_binary/1)}
              </span>
              <.icon name="hero-chevron-right" class="voice-chevron size-3.5" />
              <.stamp id={@id} at={@at} offset={@event["offset_ms"]} label="Observed" />
            </summary>
            <div class="voice-context-content">
              <pre>{Jason.encode!(Map.drop(@event, ["type", "at", "offset_ms"]), pretty: true)}</pre>
            </div>
          </details>
        </li>
      <% type when type in ["first_reply_audio", "turn_completed"] -> %>
        <li class="voice-marker" data-event-type={type}>
          <.icon
            name={if type == "first_reply_audio", do: "hero-speaker-wave", else: "hero-check"}
            class="size-4 shrink-0"
          />
          <.stamp
            id={@id}
            at={@at}
            offset={@event["offset_ms"]}
            label={
              if type == "first_reply_audio", do: "First reply audio received", else: "Turn completed"
            }
          />
        </li>
      <% _ -> %>
    <% end %>
    """
  end

  defp tool_label("tool_call"), do: "Tool call"
  defp tool_label("tool_response"), do: "Tool result"
  defp tool_label("tool_call_cancellation"), do: "Tool call cancelled"

  defp context_excerpt(text) when is_binary(text) do
    case String.split_at(text, 120) do
      {prefix, ""} -> prefix
      {prefix, _rest} -> prefix <> "…"
    end
  end

  defp context_excerpt(_), do: nil

  defp fragment(%{event: %{"type" => "first_reply_audio"}} = assigns) do
    ~H"""
    <span class="voice-fragment" data-event-type="first_reply_audio" phx-no-format><.stamp id={@id} at={parse_at(@event["at"])} offset={@event["offset_ms"]} label="First reply audio received" /></span>
    """
  end

  defp fragment(assigns) do
    ~H"""
    <span class="voice-fragment" data-event-type={@event["type"]} phx-no-format><.stamp id={@id} at={parse_at(@event["at"])} offset={@event["offset_ms"]} label="Transcript received" /><span class="voice-words">{@event["text"]}</span></span>
    """
  end

  attr :speaker, :string, required: true
  slot :inner_block, required: true

  defp speech_row(assigns) do
    ~H"""
    <div class="voice-speech" data-speaker={@speaker}>
      <span class="voice-avatar" aria-hidden="true">
        <.icon :if={@speaker == "You"} name="hero-user" class="size-4" />
        <.icon :if={@speaker == "OpenAI"} name="hero-sparkles" class="size-4" />
        <img :if={@speaker == "Gemini"} src={~p"/images/gemini.svg"} alt="" class="size-[18px]" />
      </span>
      <div class="min-w-0">
        <div class="voice-speaker">{@speaker}</div>
        <div class="voice-fragments" phx-no-format>{render_slot(@inner_block)}</div>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :at, :any, required: true
  attr :label, :string, required: true
  attr :offset, :integer, default: nil

  defp stamp(assigns) do
    ~H"""
    <span class="voice-stamp">
      <span>{@label}</span>
      <.local_time id={@id} datetime={@at} format="time_ms" />
      <span
        :if={is_integer(@offset)}
        class="voice-offset"
        title="Time since the first observed event in this turn"
      >
        +{@offset} ms
      </span>
    </span>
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
