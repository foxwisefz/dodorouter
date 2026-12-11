defmodule DodoRouter.Logs.RequestComparison do
  @moduledoc """
  Compare the normalized request with an attempt's outbound capture.
  Preserve JSON types and distinguish null from an absent field. A missing
  snapshot never means all fields were removed.
  """

  alias DodoRouter.Redact
  @max_rows 200
  @private_keys ~w(authorization proxy-authorization cookie set-cookie x-api-key x-goog-api-key api_key api-key password secret access_token refresh_token)

  def value(name, text) when is_binary(name) and is_binary(text) do
    if String.downcase(name) in @private_keys do
      "[REDACTED]"
    else
      case Jason.decode(text) do
        {:ok, decoded} -> decoded |> sanitize() |> Jason.encode!()
        _ -> Redact.redact_secrets(text)
      end
    end
  end

  def value(_, _), do: "Unavailable"

  def compare(log, attempt) do
    baseline = log.request_body || get_in(List.first(log.attempted_steps || []), ["request_body"])

    [
      section("body", body(baseline), body(attempt["outbound_body"])),
      section("headers", headers(log.request_headers), headers(attempt["outbound_headers"]))
    ]
  end

  defp body(raw) do
    case decode(raw) do
      map when is_map(map) ->
        {flags, fields} = Map.pop(map, "_truncation_flags")
        {sanitize(fields), flags not in [nil, []]}

      _ ->
        nil
    end
  end

  defp headers(raw) do
    case decode(raw) do
      pairs when is_list(pairs) ->
        headers = for [name, value] <- pairs, is_binary(name), do: {String.downcase(name), value}
        {headers |> Enum.group_by(&elem(&1, 0), &elem(&1, 1)) |> sanitize(), false}

      map when is_map(map) ->
        headers(Enum.map(map, fn {key, value} -> [key, value] end))

      _ ->
        nil
    end
  end

  defp decode(str) when is_binary(str) do
    case Jason.decode(str) do
      {:ok, decoded} -> decoded
      _ -> nil
    end
  end

  defp decode(other), do: other

  defp sanitize(value) when is_map(value) do
    Map.new(value, fn {name, nested} ->
      if String.downcase(name) in @private_keys do
        {name, "[REDACTED]"}
      else
        {name, sanitize(nested)}
      end
    end)
  end

  defp sanitize(list) when is_list(list), do: Enum.map(list, &sanitize/1)
  defp sanitize(value), do: Redact.redact_secrets(value)

  defp section(kind, left, right) do
    rows =
      if left && right,
        do: walk(elem(left, 0), elem(right, 0), [], []) |> Enum.reverse(),
        else: []

    %{
      kind: kind,
      left: capture(left),
      right: capture(right),
      rows: Enum.take(rows, @max_rows),
      more?: length(rows) > @max_rows
    }
  end

  defp capture(nil), do: nil

  defp capture({fields, truncated?}) do
    json = Jason.encode!(fields, pretty: true)

    %{
      json: json,
      truncated?: truncated? || truncated?(json),
      redacted?: String.contains?(json, "[REDACTED]")
    }
  end

  defp truncated?(text),
    do: String.contains?(text, ["[truncated]", "bytes truncated]", "[truncated,"])

  defp walk(_, _, _, acc) when length(acc) > @max_rows, do: acc
  defp walk(same, same, _path, acc), do: acc

  defp walk(left, right, path, acc) when is_map(left) and is_map(right) do
    (Map.keys(left) ++ Map.keys(right))
    |> Enum.uniq()
    |> Enum.sort()
    |> Enum.reduce_while(acc, fn name, rows ->
      rows =
        walk(Map.get(left, name, :absent), Map.get(right, name, :absent), [name | path], rows)

      if length(rows) > @max_rows, do: {:halt, rows}, else: {:cont, rows}
    end)
  end

  defp walk(left, right, path, acc) when is_list(left) and is_list(right),
    do: array(left, right, path, 0, acc)

  defp walk(left, right, path, acc) do
    before = display(left)
    after_value = display(right)

    key =
      path
      |> Enum.reverse()
      |> Enum.map_join("", fn part ->
        "/" <> (part |> String.replace("~", "~0") |> String.replace("/", "~1"))
      end)

    label =
      cond do
        String.contains?(before <> after_value, "[REDACTED]") -> "Redacted"
        truncated?(before) or truncated?(after_value) -> "Truncated"
        left == :absent -> "Added"
        right == :absent -> "Removed"
        true -> "Changed"
      end

    implication =
      if label in ["Redacted", "Truncated"],
        do: "The full values cannot be compared.",
        else: impact(path)

    [
      %{
        path: key,
        label: label,
        before: preview(before),
        after: preview(after_value),
        impact: implication
      }
      | acc
    ]
  end

  defp array([], [], _, _, acc), do: acc
  defp array(_, _, _, _, acc) when length(acc) > @max_rows, do: acc

  defp array(left, right, path, i, acc) do
    {a, left} = pop(left)
    {b, right} = pop(right)
    array(left, right, path, i + 1, walk(a, b, [Integer.to_string(i) | path], acc))
  end

  defp pop([]), do: {:absent, []}
  defp pop([x | xs]), do: {x, xs}
  defp display(:absent), do: "Absent"
  defp display(value), do: Jason.encode!(value)

  defp preview(str) when byte_size(str) > 480 do
    {head, tail} = String.split_at(str, 480)
    if tail == "", do: str, else: head <> "… (preview)"
  end

  defp preview(str), do: str

  def impact(path) do
    cond do
      "cache_control" in path ->
        "Cache reuse and input cost may change."

      "model" in path ->
        "The selected model determines capabilities and pricing."

      Enum.any?(path, &(&1 in ~w(temperature top_p seed))) ->
        "The sampling settings may change which tokens are selected."

      Enum.any?(path, &(&1 in ~w(max_tokens max_output_tokens max_completion_tokens))) ->
        "The response length limit may differ."

      Enum.any?(path, &(&1 in ~w(tools tool_choice functions))) ->
        "Check whether the provider can call the intended tool."

      Enum.any?(path, &(&1 in ~w(messages system instructions input))) ->
        "Changes to context can affect the response or cache reuse."

      "stream" in path ->
        "Response delivery may switch between streaming and buffered output."

      true ->
        nil
    end
  end
end
