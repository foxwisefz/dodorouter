defmodule DodoRouter.Proxy.GeminiLiveSetup do
  @moduledoc "The text-only portion of an accepted Gemini Live setup retained with its turns."

  @max_bytes 64 * 1024
  @max_parts 128

  def capture(setup) do
    instruction = setup["systemInstruction"] || setup["system_instruction"]

    {parts, _bytes_left, _parts_left, flags} =
      case instruction do
        %{"parts" => parts} when is_list(parts) ->
          Enum.reduce_while(parts, {[], @max_bytes, @max_parts, []}, &capture_part/2)

        _ ->
          {[], @max_bytes, @max_parts, []}
      end

    captured_setup =
      case parts do
        [] -> %{}
        _ -> %{"systemInstruction" => %{"parts" => Enum.reverse(parts)}}
      end

    {Jason.encode!(%{"setup" => captured_setup}), flags}
  end

  defp capture_part(%{"text" => text}, {parts, bytes_left, parts_left, []})
       when is_binary(text) and text != "" do
    cond do
      parts_left == 0 or bytes_left == 0 ->
        {:halt, {parts, bytes_left, parts_left, ["gemini_system_instruction_truncated"]}}

      byte_size(text) > bytes_left ->
        prefix = String.byte_slice(text, 0, bytes_left)
        parts = if prefix == "", do: parts, else: [%{"text" => prefix} | parts]
        {:halt, {parts, 0, parts_left - 1, ["gemini_system_instruction_truncated"]}}

      true ->
        {:cont, {[%{"text" => text} | parts], bytes_left - byte_size(text), parts_left - 1, []}}
    end
  end

  defp capture_part(_part, acc), do: {:cont, acc}
end
