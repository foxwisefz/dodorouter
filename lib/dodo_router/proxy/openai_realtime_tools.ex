defmodule DodoRouter.Proxy.OpenAIRealtimeTools do
  @moduledoc false

  @limit 64 * 1024
  @items 128
  @flag "realtime_tools_truncated"
  @tool_fields ~w(type name description parameters strict server_label server_description allowed_tools require_approval)
  @call_fields ~w(type id status call_id name arguments server_label output)
  @result_fields ~w(type id status call_id output)

  def options(source) do
    fields = Map.take(source, ["tool_choice"])

    fields =
      case fields["tool_choice"] do
        %{} = choice ->
          Map.put(fields, "tool_choice", Map.take(choice, ~w(type name server_label)))

        _ ->
          fields
      end

    {fields, flags} = bounded(fields)

    case source["tools"] do
      tools when is_list(tools) ->
        {tools, extra} = collect(tools, &tool/1)
        {Map.put(fields, "tools", tools), Enum.uniq(flags ++ extra)}

      _ ->
        {fields, flags}
    end
  end

  defp tool(%{} = tool), do: Map.take(tool, @tool_fields)
  defp tool(_), do: nil

  def calls(output), do: collect(output, &call/1)

  defp call(%{"type" => type} = item) when type in ["function_call", "mcp_call"],
    do: Map.take(item, @call_fields)

  defp call(_), do: nil

  def result(item), do: item |> Map.take(@result_fields) |> bounded()

  def append({items, flags}, item) do
    if length(items) < @items and encoded_size([item | items]) <= @limit,
      do: {items ++ [item], flags},
      else: {items, Enum.uniq([@flag | flags])}
  end

  defp collect(items, select) do
    {entries, _, _, flags} =
      Enum.reduce_while(items, {[], 0, 2, []}, fn raw, {entries, count, bytes, flags} = acc ->
        case select.(raw) do
          nil ->
            {:cont, acc}

          item ->
            {item, extra} = bounded(item)
            bytes = bytes + encoded_size(item) + if(count > 0, do: 1, else: 0)

            if count < @items and bytes <= @limit do
              {:cont, {[item | entries], count + 1, bytes, Enum.uniq(flags ++ extra)}}
            else
              {:halt, {entries, count, bytes, Enum.uniq([@flag | flags])}}
            end
        end
      end)

    {Enum.reverse(entries), flags}
  end

  # Keep identifying fields when an oversized schema, argument or result is omitted.
  defp bounded(item) do
    if encoded_size(item) <= @limit - 2 do
      {item, []}
    else
      identity =
        for {key, value} <- Map.take(item, ~w(type id name call_id status server_label)),
            is_binary(value) and byte_size(value) <= 1024,
            into: %{},
            do: {key, value}

      {identity, [@flag]}
    end
  end

  defp encoded_size(value), do: value |> Jason.encode_to_iodata!() |> IO.iodata_length()
end
