defmodule DodoRouter.Logs.PlaygroundDraft do
  @moduledoc "Editable text from a saved turn. Never carries headers, media or tool arguments."

  def from_log(%{request_body: body, call_type: type})
      when is_binary(body) and type != "realtime" do
    with {:ok, %{"messages" => messages} = request} when is_list(messages) <- Jason.decode(body),
         %{"content" => content} <-
           Enum.find(Enum.reverse(messages), &match?(%{"role" => "user"}, &1)),
         text when text != "" <- plain(content) do
      system =
        Enum.find_value(messages, "", fn
          %{"role" => "system", "content" => prompt} -> plain(prompt)
          _ -> nil
        end)

      %{text: text, system: plain(request["system"] || system)}
    else
      _ -> nil
    end
  end

  def from_log(_), do: nil

  defp plain(content) when is_binary(content), do: content

  defp plain(parts) when is_list(parts) do
    for(
      %{"type" => type, "text" => text} <- parts,
      type in ["text", "input_text"],
      is_binary(text),
      do: text
    )
    |> Enum.join("\n")
  end

  defp plain(_), do: ""
end
