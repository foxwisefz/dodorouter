defmodule DodoRouter.Logs.XAIResponses do
  @moduledoc "Read native Responses evidence without translating it to chat messages."

  @counters ~w(x_posts_fetched x_users_fetched x_search_calls web_search_calls web_pages_fetched)
  @calls ~w(x_search_call web_search_call function_call custom_tool_call)

  def read(%{final_provider: "xai"} = log) do
    request = decode(log.request_body)
    response = decode(log.response_body)

    if Map.has_key?(request, "input") or is_list(response["output"]) or
         response["object"] == "response" do
      output = List.wrap(response["output"])
      events = List.wrap(response["dodo_stream_events"])

      completed = for %{"type" => "response.output_item.done", "item" => item} <- events, do: item
      output = if output == [], do: completed, else: output

      event_annotations =
        for %{"type" => "response.output_text.annotation.added", "annotation" => annotation} <-
              events,
            do: annotation

      parts =
        for %{"type" => "message", "content" => content} <- output,
            part <- List.wrap(content),
            is_map(part),
            do: part

      annotations = for part <- parts, a <- List.wrap(part["annotations"]), do: a
      usage = if is_map(response["usage"]), do: response["usage"], else: %{}

      counters =
        for map <- [
              usage,
              usage["server_side_tool_usage"],
              usage["server_side_tool_usage_details"]
            ],
            is_map(map),
            {key, n} <- map,
            key in @counters,
            is_number(n),
            into: %{},
            do: {key, n}

      %{
        input: request["input"],
        tools: Map.take(request, ~w(tools tool_choice)),
        calls: for(%{"type" => type} = item <- output, type in @calls, do: item),
        answer: for(%{"text" => text} <- parts, is_binary(text), do: text),
        citations:
          (annotations ++ event_annotations ++ List.wrap(response["citations"]))
          |> Enum.flat_map(&citation/1)
          |> Enum.uniq_by(& &1.url),
        counters: counters,
        usage: usage,
        events_truncated: response["dodo_stream_events_truncated"] == true,
        events: events
      }
    end
  end

  def read(_), do: nil

  defp decode(json) do
    case Jason.decode(json || "") do
      {:ok, data} when is_map(data) -> data
      _ -> %{}
    end
  end

  defp citation(url) when is_binary(url), do: citation(%{"url" => url})

  defp citation(%{"url" => url} = annotation) when is_binary(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host, userinfo: nil}}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        title = annotation["title"]
        [%{url: url, title: if(is_binary(title) and title != "", do: title, else: host)}]

      _ ->
        []
    end
  end

  defp citation(_), do: []

  def label(%{"name" => name}) when is_binary(name), do: name
  def label(%{"type" => type}), do: type
end
