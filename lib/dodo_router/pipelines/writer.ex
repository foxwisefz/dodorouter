defmodule DodoRouter.Pipelines.Writer do
  @moduledoc """
  Start speech as soon as the writer emits a sentence. The adapter still
  consumes the rest of the stream, including the final usage event.
  """
  alias DodoRouter.Pipelines.Sentence

  # Speech accepts at most 5,000 Unicode codepoints. Longer unbroken
  # passages use the normal completed-script path.
  @prefix_bytes 5000 * 4

  def supports?(target), do: target.step.provider in ~w(wafer google moonshot openai)

  def stream(target, request, secret, on_delta, cancelled?) do
    request = Map.put(request, "stream", true)

    # Adapters invoke the callback synchronously with complete, normalized
    # SSE events and no accumulator. Scope the prefix to this call.
    key = make_ref()
    started = now()

    send_chunk = fn event ->
      time = now()

      if time >= Process.get({key, :check}, started) do
        if cancelled?.(), do: throw({key, :cancelled})
        Process.put({key, :check}, time + 100)
      end

      case Process.get(key, "") do
        :finished -> :ok
        elapsed when is_integer(elapsed) -> :ok
        prefix -> next(key, prefix, event, started, on_delta)
      end
    end

    try do
      case target.adapter.stream(request, target.step, secret, send_chunk, []) do
        {:ok, body, meta} ->
          body = Map.put(body, "_writer_started_ms", started)

          case Process.get(key) do
            ms when is_integer(ms) -> {:ok, Map.put(body, "_first_sentence_ms", ms), meta}
            _ -> {:ok, body, meta}
          end

        error ->
          error
      end
    catch
      {^key, :cancelled} -> {:error, :cancelled, %{}}
    after
      Process.delete(key)
      Process.delete({key, :check})
    end
  end

  defp next(key, prefix, "data: " <> json, started, on_delta) do
    with {:ok, %{"choices" => [%{"delta" => %{"content" => text}} | _]}}
         when is_binary(text) and text != "" <- Jason.decode(json) do
      buffer = prefix <> text

      cond do
        byte_size(buffer) > @prefix_bytes ->
          Process.put(key, :finished)

        Regex.match?(~r/[.!?。！？؟\n]/u, text) ->
          case Sentence.first(buffer) do
            nil ->
              Process.put(key, buffer)

            first ->
              Process.put(key, now() - started)
              on_delta.(first, started)
          end

        true ->
          Process.put(key, buffer)
      end
    end

    :ok
  end

  defp next(_, _, _, _, _), do: :ok

  defp now, do: System.monotonic_time(:millisecond)
end
