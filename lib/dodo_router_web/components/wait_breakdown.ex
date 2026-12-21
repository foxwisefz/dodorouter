defmodule DodoRouterWeb.WaitBreakdown do
  @moduledoc "A bounded view of request intervals on the conversation clock."
  use DodoRouterWeb, :html

  def build(trace, focus_id) do
    requests = for %{name: "request"} = e <- trace.events, not Map.has_key?(e, :event_id), do: e

    if requests != [] do
      live_audio =
        for %{name: "first_reply_audio"} = e <- trace.events,
            not Map.has_key?(e, :event_id),
            do: {e.offset_ms, e.log_id}

      speech_audio =
        for e <- requests,
            speech?(e),
            ms = e.attributes["first_audio_ms"],
            is_integer(ms) and ms >= 0 and ms <= e.duration_ms,
            do: {e.offset_ms + ms, e.log_id}

      {audio, audio_id} = Enum.min(live_audio ++ speech_audio, fn -> {nil, nil} end)
      focused = Enum.find(requests, &(&1.log_id == focus_id))
      first = Enum.find(requests, &(&1.log_id == audio_id))

      subject =
        focused || first || Enum.find(requests, &speech?/1) ||
          Enum.max_by(requests, & &1.duration_ms)

      speech = if speech?(subject), do: subject, else: first
      writer = speech && linked_writer(speech, requests)
      explain = if writer == subject, do: speech, else: subject

      rows =
        ([subject, writer, first] ++ requests)
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq_by(& &1.log_id)
        |> Enum.take(6)
        |> Enum.sort_by(& &1.offset_ms)

      %{
        rows: rows,
        count: length(requests),
        total: max(trace.duration_ms, 1),
        subject: subject,
        missing: is_binary(focus_id) and is_nil(focused),
        story: story(explain, writer),
        audio: audio,
        playback: trace.summary.first_playback_ms,
        voice:
          audio || trace.summary.first_playback_ms ||
            Enum.any?(requests, &(&1.attributes["call_type"] in ["speech", "realtime"]))
      }
    end
  end

  defp speech?(e), do: e.attributes["call_type"] == "speech"

  defp linked_writer(e, requests) do
    if speech?(e) and e.duration_ms > 0 do
      refs = Enum.reject([e.parent_span_id, e.cause_id], &(&1 in [nil, ""]))

      case Enum.filter(requests, &(&1.span_id in refs)) do
        [%{track: "writing"} = writer]
        when writer.offset_ms <= e.offset_ms and writer.log_id != e.log_id and
               writer.duration_ms > 0 ->
          writer

        _ ->
          nil
      end
    end
  end

  defp story(e, writer) do
    ms = e.attributes["first_audio_ms"]

    cond do
      e.status in ["error", "failed", "cancelled"] ->
        if e.status == "cancelled",
          do: "#{e.label} was cancelled.",
          else: "#{e.label} failed. Inspect its routing attempts."

      speech?(e) ->
        intro =
          if writer do
            "Synthesis started #{time(e.offset_ms - writer.offset_ms)} after the linked writer started."
          else
            "No linked writer could be identified. Check the speech request’s parent span."
          end

        if is_integer(ms) and ms >= 0 and ms <= e.duration_ms,
          do: intro <> " First audio arrived #{time(ms)} into synthesis.",
          else: intro

      e.duration_ms == 0 ->
        "Request duration unavailable. Inspect the log for recorded events."

      true ->
        "#{e.label} ran for #{time(e.duration_ms)}. Inspect its routing attempts."
    end
  end

  defp time(nil), do: "Not recorded"
  defp time(n) when n < 1000, do: "#{n} ms"
  defp time(n) when rem(n, 1000) == 0, do: "#{div(n, 1000)} s"
  defp time(n), do: "#{n / 1000} s"

  defp inspect_path(session_id, params, %{log_id: id, status: status}) do
    back =
      ~p"/sessions/#{session_id}/timeline?#{Map.put(params, "request_id", id)}" <> "#stage-#{id}"

    query = Map.take(params, ["application_id"]) |> Map.put("return_to", back)
    query = if status in ["error", "fallback"], do: Map.put(query, "tab", "trace"), else: query
    ~p"/logs/#{id}?#{query}"
  end

  def panel(assigns) do
    ~H"""
    <section id="wait-breakdown" class="rounded-2xl border border-base-300 bg-base-100 p-5">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div class="min-w-0 flex-1 basis-72">
          <h2 class="font-semibold tracking-tight text-lg">Where did the wait go?</h2>
          <p :if={@wait.missing} class="text-sm text-warning">
            The selected request is outside this trace.
          </p>
          <p id="wait-story" class="mt-1 text-sm text-base-content/70 break-words">{@wait.story}</p>
        </div>
        <dl :if={@wait.voice} class="flex gap-6 text-xs text-base-content/65">
          <div id="wait-audio">
            <dt><i class="wait-dot bg-primary" /> First audio at router</dt>
            <dd class="text-base font-semibold tabular-nums text-base-content">
              {time(@wait.audio)}
            </dd>
          </div>
          <div id="wait-playback">
            <dt><i class="wait-dot bg-teal-500" /> First app playback</dt>
            <dd class="text-base font-semibold tabular-nums text-base-content">
              {time(@wait.playback)}
            </dd>
          </div>
        </dl>
      </div>
      <div class="my-4">
        <.link
          :for={row <- @wait.rows}
          navigate={inspect_path(@session_id, @params, row)}
          id={"stage-#{row.log_id}"}
          data-focused={to_string(row.log_id == @wait.subject.log_id)}
          class="wait-row group"
          title={"Inspect #{row.router} · #{row.label}"}
        >
          <div class="min-w-0">
            <div class="truncate font-medium">
              <span :if={row.status in ["error", "failed", "cancelled"]} class="text-error">{row.status} · </span>{row.label}
            </div>
            <div class="truncate text-xs text-base-content/60">{row.router} · {row.track}</div>
          </div>
          <div class="wait-track">
            <span
              class="wait-interval"
              style={"left: #{100*row.offset_ms/@wait.total}%; width: #{100*row.duration_ms/@wait.total}%"}
            />
            <span
              :if={@wait.audio}
              class="wait-tick bg-primary"
              style={"left: #{100*@wait.audio/@wait.total}%"}
            />
            <span
              :if={@wait.playback}
              class="wait-tick bg-teal-500"
              style={"left: #{100*@wait.playback/@wait.total}%"}
            />
          </div>
          <div class="text-right tabular-nums">
            <div class="font-medium">
              {if row.duration_ms > 0, do: time(row.duration_ms), else: "—"}
            </div>
            <div class="text-xs text-base-content/60">at {time(row.offset_ms)}</div>
          </div>
          <span class="inline-flex items-center gap-1 text-xs text-primary group-hover:underline">
            Inspect <.icon name="hero-arrow-right" class="size-3" />
          </span>
        </.link>
      </div>
      <div class="flex flex-wrap items-center justify-between gap-2 text-xs">
        <p class="text-base-content/60">
          Times from trace start. Request starts are estimates. Overlapping requests share time.
          <span :if={@wait.voice}>Playback times come from the app.</span>
        </p>
        <a href="#conversation-player" class="font-medium text-primary hover:underline">
          View timeline · {length(@wait.rows)} of {@wait.count} shown ↓
        </a>
      </div>
    </section>
    """
  end
end
