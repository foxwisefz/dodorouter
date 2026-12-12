defmodule DodoRouter.Traces.OTLP do
  @moduledoc """
  Projects OTLP/HTTP JSON spans and their timed events onto the application
  timeline. Only the documented subset is retained, never raw export bodies.
  """

  def decode(%{"resourceSpans" => resources}, session) when is_list(resources) do
    events =
      for resource <- resources,
          source = resource_attributes(resource),
          scope <- children(resource, "scopeSpans"),
          span <- children(scope, "spans"),
          event <- expand(span, source, session),
          do: event

    {:ok, events, nil}
  catch
    :invalid_otlp -> {:error, "Invalid OTLP span, event or attribute."}
  end

  def decode(_, _), do: {:error, "Supply an OTLP JSON resourceSpans array."}

  defp resource_attributes(resource) when is_map(resource),
    do: attributes(Map.get(resource, "resource", %{}))

  defp resource_attributes(_), do: invalid!()

  defp expand(span, source, session) when is_map(span) do
    trace_id = hex_id(span["traceId"], 32)
    span_id = hex_id(span["spanId"], 16)
    parent = if span["parentSpanId"] not in [nil, ""], do: hex_id(span["parentSpanId"], 16)
    start = integer(span["startTimeUnixNano"])
    stop = integer(span["endTimeUnixNano"])
    if stop < start or stop > 18_446_744_073_709_551_615, do: invalid!()
    attrs = attributes(span)
    key = "#{trace_id}:#{span_id}"

    base = %{
      "event_id" => key,
      "session_id" => attrs["session.id"] || source["session.id"] || session || trace_id,
      "request_id" => attrs["dodo.request_id"],
      "span_id" => span_id,
      "parent_span_id" => parent,
      "name" => span["name"],
      "occurred_at" => instant(start),
      "attributes" =>
        Map.merge(attrs, %{
          "trace_id" => trace_id,
          "service.name" => source["service.name"],
          "duration_ms" => div(stop - start, 1_000_000)
        })
    }

    events =
      for {event, i} <- Enum.with_index(children(span, "events")) do
        attrs = attributes(event)

        %{
          base
          | "event_id" => "#{key}:#{i}",
            "name" => event["name"],
            "occurred_at" => instant(integer(event["timeUnixNano"])),
            "attributes" => Map.put(attrs, "trace_id", trace_id)
        }
      end

    [base | events]
  end

  defp expand(_, _, _), do: invalid!()

  defp children(obj, name) when is_map(obj) do
    case Map.get(obj, name, []) do
      values when is_list(values) -> values
      _ -> invalid!()
    end
  end

  defp children(_, _), do: invalid!()

  defp attributes(obj) do
    Map.new(children(obj, "attributes"), fn
      %{"key" => key, "value" => val} when is_binary(key) -> {key, value(val)}
      _ -> invalid!()
    end)
  end

  defp value(%{"stringValue" => s}) when is_binary(s), do: s
  defp value(%{"boolValue" => b}) when is_boolean(b), do: b
  defp value(%{"intValue" => n}), do: integer(n)
  defp value(%{"doubleValue" => n}) when is_number(n), do: n
  defp value(%{"arrayValue" => v}), do: Enum.map(children(v, "values"), &value/1)
  defp value(%{"kvlistValue" => v}), do: attributes(%{"attributes" => children(v, "values")})
  defp value(_), do: invalid!()

  defp integer(n)
       when is_integer(n) and n in -9_223_372_036_854_775_808..18_446_744_073_709_551_615, do: n

  defp integer(s) when is_binary(s) and byte_size(s) <= 20 do
    case Integer.parse(s) do
      {n, ""} -> integer(n)
      _ -> invalid!()
    end
  end

  defp integer(_), do: invalid!()

  defp hex_id(hex, n) when is_binary(hex) and byte_size(hex) == n do
    case Base.decode16(hex, case: :mixed) do
      {:ok, bytes} ->
        if :binary.decode_unsigned(bytes) == 0, do: invalid!(), else: String.downcase(hex)

      _ ->
        invalid!()
    end
  end

  defp hex_id(_, _), do: invalid!()

  defp instant(ns) when ns >= 0, do: DateTime.from_unix!(ns, :nanosecond)
  defp instant(_), do: invalid!()
  defp invalid!, do: throw(:invalid_otlp)
end
