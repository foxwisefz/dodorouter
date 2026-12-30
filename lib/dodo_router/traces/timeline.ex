defmodule DodoRouter.Traces.Timeline do
  @moduledoc "A router-independent projection of recorded requests, media and application evidence."
  import Ecto.Query
  alias DodoRouter.{Accounts.Scope, Logs.RequestLog, Logs.VoiceClip, Repo, Routers.Router}
  alias DodoRouter.Traces.{Event, GPTLivePricing, Headers}
  alias DodoRouter.Logs.XAIResponses

  @max_requests 500
  @max_events 2000
  @tracks ~w(microphone model tools writing synthesis playback application)

  def fetch(%Scope{user: user}, session_id, opts \\ []) do
    routers =
      Repo.all(from r in Router, where: r.user_id == ^user.id, select: {r.id, r.slug})
      |> Map.new()

    allowed = Keyword.get(opts, :router_ids, Map.keys(routers))
    ids = Map.keys(Map.take(routers, allowed))
    bodies = Keyword.get(opts, :bodies, true)

    logs =
      Repo.all(
        from l in RequestLog,
          where: l.router_id in ^ids and l.session_id == ^session_id,
          order_by: [asc: l.inserted_at, asc: l.id],
          limit: @max_requests + 1,
          select: %{
            id: l.id,
            request_id: l.request_id,
            router_id: l.router_id,
            session_name: l.session_name,
            inserted_at: l.inserted_at,
            call_type: l.call_type,
            status: l.status,
            final_provider: l.final_provider,
            final_model: l.final_model,
            latency_ms: l.latency_ms,
            ttfb_ms: l.ttfb_ms,
            cost: l.estimated_cost_usd,
            list_cost: l.list_cost_usd,
            flags: l.truncation_flags,
            request_headers: l.request_headers,
            xai_truncated:
              fragment(
                "? = 'xai' AND ((? AND octet_length(?) > 65536) OR octet_length(?) > 524288)",
                l.final_provider,
                ^bodies,
                l.request_body,
                l.response_body
              ),
            request_body:
              fragment(
                "CASE WHEN ? = 'xai' AND ? AND octet_length(?) <= 65536 THEN ? END",
                l.final_provider,
                ^bodies,
                l.request_body,
                l.request_body
              ),
            response_body:
              fragment(
                "CASE WHEN (? IN ('realtime','speech') OR ? = 'xai') AND octet_length(?) <= 524288 THEN ? END",
                l.call_type,
                l.final_provider,
                l.response_body,
                l.response_body
              )
          }
      )

    app =
      Repo.all(
        from e in Event,
          where: e.router_id in ^ids and e.session_id == ^session_id,
          order_by: [asc: e.occurred_at, asc: e.id],
          limit: @max_events + 1
      )

    if logs == [] and app == [] do
      {:error, "No conversation with this session ID in the available routers."}
    else
      truncated =
        length(logs) > @max_requests or length(app) > @max_events or
          Enum.any?(logs, fn log ->
            log.xai_truncated == true or "timeline_truncated" in (log.flags || []) or
              (log.call_type == "realtime" and is_nil(log.response_body) and log.status != "error")
          end)

      {logs, pricing} =
        logs |> Enum.take(@max_requests) |> Enum.map(&decode_body/1) |> GPTLivePricing.price()

      app = Enum.take(app, @max_events)
      clips = clips(Enum.map(logs, & &1.id))
      by_request = Map.new(logs, &{&1.request_id, &1.id})

      requests =
        Enum.flat_map(logs, fn l ->
          log_events(
            l,
            routers[l.router_id],
            Map.get(clips, l.id, []),
            bodies,
            Keyword.get(opts, :dashboard, true)
          )
        end)

      events =
        requests ++
          Enum.map(app, &application_event(&1, routers[&1.router_id], by_request, bodies))

      sorted = Enum.sort_by(events, & &1.offset_ms)
      origin = hd(sorted).offset_ms
      normalized = Enum.map(sorted, fn e -> %{e | offset_ms: e.offset_ms - origin} end)
      duration = Enum.max(Enum.map(normalized, &(&1.offset_ms + &1.duration_ms)))

      {:ok,
       %{
         session_id: session_id,
         name: Enum.find_value(logs, & &1.session_name),
         started_at: DateTime.from_unix!(origin, :millisecond),
         duration_ms: duration,
         routers: Enum.uniq(Enum.map(normalized, & &1.router)),
         events: normalized,
         summary: summary(normalized, logs, app, pricing),
         truncated: truncated,
         next_offset: nil
       }}
    end
  end

  defp clips(ids) do
    from(c in VoiceClip,
      where: c.log_id in ^ids,
      select: %{
        id: c.log_id,
        side: c.side,
        at: c.started_at_ms,
        length: c.duration_ms,
        size: fragment("octet_length(?)", c.wav),
        header: fragment("substring(? from 25 for 4)", c.wav)
      }
    )
    |> Repo.all()
    |> Enum.group_by(& &1.id)
  end

  defp decode_body(l) do
    body =
      case l.call_type in ["realtime", "speech"] && Jason.decode(l.response_body || "") do
        {:ok, obj} when is_map(obj) -> obj
        _ -> %{}
      end

    Map.put(l, :body, body)
  end

  defp log_events(l, router, clips, bodies, dashboard) do
    headers = Headers.read(l.request_headers)

    body = l.body
    finish = DateTime.to_unix(l.inserted_at, :millisecond)

    track =
      case headers["x-dodo-track"] do
        t when t in @tracks -> t
        _ when l.call_type == "speech" -> "synthesis"
        _ when l.call_type == "realtime" -> "model"
        _ -> "writing"
      end

    base = %{
      id: l.id,
      request_id: l.request_id,
      log_id: l.id,
      router: router,
      span_id: headers["x-dodo-span-id"] || l.request_id,
      parent_span_id: headers["x-dodo-parent-span-id"],
      cause_id: headers["x-dodo-cause-id"],
      status: body["status"] || l.status,
      track: track,
      name: "request",
      label: l.final_model || l.call_type || "Request",
      duration_ms: max(l.latency_ms || 0, 0),
      offset_ms: finish - max(l.latency_ms || 0, 0),
      attributes:
        Map.merge(
          %{
            "provider" => l.final_provider,
            "call_type" => l.call_type,
            "ttfb_ms" => l.ttfb_ms,
            "cost_usd" => money(l.cost),
            "list_cost_usd" => money(l.list_cost),
            "timing" =>
              if(l.latency_ms,
                do: "estimated from log time and latency",
                else: "first observation through log time"
              )
          },
          Map.take(
            body,
            ~w(voice output_format bytes chunks duration_ms characters character_cost first_audio_ms)
          )
        )
    }

    timed =
      for {item, i} <- Enum.with_index(List.wrap(body["timeline"])),
          is_map(item),
          is_binary(item["type"]) do
        name = item["type"]
        # Live turns carry wall time. Continuous replays use only elapsed
        # time from the start of this request, before session normalization.
        fallback =
          case item["offset_ms"] do
            n when is_integer(n) and n >= 0 and n <= base.duration_ms -> base.offset_ms + n
            _ -> finish
          end

        at = timestamp(item["at"], fallback)

        duration =
          case item["duration_ms"] do
            ms when is_integer(ms) and ms >= 0 -> min(ms, max(0, finish - at))
            _ -> 0
          end

        label = if bodies, do: item["text"] || item["name"] || name, else: name

        lane =
          case name do
            name when name in ~w(input_transcript microphone speech_started) -> "microphone"
            "playback." <> _ -> "playback"
            "listener_decision" -> "application"
            "tool_" <> _ -> "tools"
            _ -> "model"
          end

        %{
          base
          | id: "#{l.id}:#{i}",
            name: name,
            label: label,
            offset_ms: at,
            duration_ms: duration,
            status:
              cond do
                item["evidence"] == "simulated" -> "simulated"
                name == "turn_completed" -> base.status
                true -> "observed"
              end,
            track: lane,
            parent_span_id: base.span_id,
            span_id: item["id"],
            cause_id: nil,
            attributes: if(bodies, do: Map.drop(item, ~w(type at text offset_ms)), else: %{})
        }
      end

    audio =
      Enum.map(clips, fn c ->
        length = clip_length(c)
        first = Enum.find(timed, &(&1.name == "first_reply_audio"))

        at =
          c.at ||
            if(c.side == "output" and first != nil, do: first.offset_ms, else: finish - length)

        status = Map.get(body["audio_capture"] || %{}, c.side, "saved")

        event = %{
          base
          | id: "#{l.id}:#{c.side}",
            track: if(c.side == "input", do: "microphone", else: track),
            name: "audio." <> c.side,
            label: if(c.side == "input", do: "Microphone", else: "Generated audio"),
            offset_ms: at,
            duration_ms: length,
            span_id: nil,
            parent_span_id: base.span_id,
            cause_id: nil,
            status: status,
            attributes: %{
              "side" => c.side,
              "timing" => if(c.at, do: "first chunk at router", else: "approximate")
            }
        }

        if dashboard, do: Map.put(event, :audio_url, "/logs/#{l.id}/audio/#{c.side}"), else: event
      end)

    start = Enum.reduce(timed ++ audio, base.offset_ms, fn e, acc -> min(acc, e.offset_ms) end)
    request = %{base | offset_ms: start, duration_ms: finish - start}

    case XAIResponses.read(l) do
      nil -> [request | timed ++ audio]
      data -> xai_events(request, data, bodies, finish)
    end
  end

  # Output order is observable. Per-call timestamps generally are not.
  defp xai_events(request, data, bodies, finish) do
    evidence =
      if bodies do
        Map.merge(data.tools, %{
          "citations" => Enum.map(data.citations, & &1.url),
          "saved_stream_events" => length(data.events),
          "stream_events_truncated" => data.events_truncated
        })
      else
        %{}
      end

    attrs = request.attributes |> Map.merge(data.counters) |> Map.merge(evidence)

    calls =
      for {call, index} <- Enum.with_index(data.calls), bodies do
        id = "#{request.id}:tool:#{index}"

        %{
          request
          | id: id,
            track: "tools",
            name: call["type"],
            label: XAIResponses.label(call),
            parent_span_id: request.span_id,
            span_id: id,
            cause_id: nil,
            offset_ms: finish,
            duration_ms: 0,
            status: "observed",
            attributes:
              Map.put(call, "timing", "observed in response, individual call time unknown")
        }
      end

    [%{request | attributes: attrs} | calls]
  end

  defp timestamp(value, default) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, time, _} -> DateTime.to_unix(time, :millisecond)
      _ -> default
    end
  end

  defp timestamp(_, default), do: default

  defp clip_length(%{length: n}) when is_integer(n), do: n

  defp clip_length(%{header: <<rate::little-32>>, size: n}) when rate > 0 and n > 44,
    do: round((n - 44) * 500 / rate)

  defp clip_length(_), do: 0

  defp application_event(e, router, by_request, bodies) do
    duration =
      case e.attributes["duration_ms"] do
        n when is_integer(n) and n in 0..86_400_000 -> n
        _ -> 0
      end

    %{
      id: "app:" <> e.id,
      event_id: e.event_id,
      name: e.name,
      label: e.name,
      request_id: e.request_id,
      log_id: by_request[e.request_id],
      router: router,
      span_id: e.span_id,
      parent_span_id: e.parent_span_id,
      cause_id: e.cause_id,
      offset_ms: DateTime.to_unix(e.occurred_at, :millisecond),
      duration_ms: duration,
      track: lane(e.name),
      status: List.last(String.split(e.name, ".")),
      attributes: if(bodies, do: e.attributes, else: %{})
    }
  end

  defp lane("context." <> _), do: "memory"
  defp lane("memory." <> _), do: "memory"
  defp lane("playback." <> _), do: "playback"
  defp lane("audio.delivered"), do: "playback"
  defp lane("audio.synthesized"), do: "synthesis"
  defp lane("tts." <> _), do: "synthesis"
  defp lane("synthesis." <> _), do: "synthesis"
  defp lane("speech." <> _), do: "microphone"
  defp lane(_), do: "application"

  def interruption?(e),
    do:
      e.name in ~w(interrupted playback.interrupted playback.discarded tool_call_cancellation) or
        (e.name == "request" and e.status in ~w(interrupted cancelled)) or
        String.ends_with?(e.name, [".cancelled", ".canceled", ".interrupted"])

  defp money(nil), do: nil
  defp money(amount), do: Decimal.to_float(amount)

  defp summary(events, logs, app, {live, partial}) do
    costs = Enum.reject(Enum.map(logs, & &1.cost), &is_nil/1)

    known = if partial, do: [partial | costs], else: costs
    total = if known != [], do: money(Enum.reduce(known, &Decimal.add/2))
    # A provisional connection with no usage yet has no price, even if all
    # its incremental counters start at zero.
    total = if live && live.provisional && total == 0, do: nil, else: total

    summary = %{
      requests: length(logs),
      application_events: length(app),
      first_playback_ms:
        Enum.find_value(events, fn e ->
          if e.name == "playback.started" and Map.has_key?(e, :event_id), do: e.offset_ms
        end),
      interruptions: Enum.count(events, &interruption?/1),
      cost_usd: total,
      unpriced_requests: length(logs) - length(costs)
    }

    if live, do: Map.put(summary, :gpt_live, live), else: summary
  end
end
