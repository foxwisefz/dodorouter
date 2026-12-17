defmodule DodoRouterWeb.GeminiStreamTiming do
  @moduledoc """
  Correlates Gemini data frames with Bandit's synchronous transport writes.
  Only the send observations cross the callback boundary via the process
  dictionary. Never copy telemetry measurements (they include wire data).
  """
  require Logger

  @limit 4096
  @columns ~w(seq arrival_us dispatch_us sent_us send queue_in queue_out pending_bytes bytes audio_us output_transcript complete interrupted)
  defstruct [:socket, :origin, :utc, :arrival, :dispatch, :queue, batch: [], rows: [], count: 0]

  def new(adapter) do
    # Install on demand so this also works following a hot upgrade.
    :telemetry.attach_many(
      __MODULE__,
      [
        [:thousand_island, :connection, :send],
        [:thousand_island, :connection, :send_error]
      ],
      &__MODULE__.on_send/4,
      nil
    )

    %__MODULE__{socket: socket(adapter), origin: now(), utc: DateTime.utc_now()}
  end

  defp socket({Bandit.Adapter, %{transport: %{socket: %ThousandIsland.Socket{} = socket}}}),
    do: {socket.transport_module, socket.socket}

  defp socket(_), do: nil

  defp now, do: System.monotonic_time(:microsecond)

  defp depth do
    {:message_queue_len, n} = Process.info(self(), :message_queue_len)
    n
  end

  def begin_batch(state) do
    arrival = now()
    queue = depth()
    state = flush(state)
    %{state | timing: %{state.timing | arrival: arrival, queue: queue}}
  end

  # A setup acknowledgement may share a read with the first turn.
  def skip(t), do: %{t | batch: [{:skip, nil} | t.batch]}

  def frame(t, content, bytes, complete) do
    transcript = is_map(content["outputTranscription"] || content["output_transcription"])
    fields = [bytes, audio_us(content), transcript, complete, content["interrupted"] == true]
    %{t | batch: [{fields, nil} | t.batch]}
  end

  def finish(%{batch: [{fields, nil} | rest]} = t, report) do
    %{t | batch: [{fields, report} | rest]}
  end

  def dispatch(result) do
    index = tuple_size(result) - 1
    state = elem(result, index)
    t = state.timing

    if t.batch == [] do
      result
    else
      # Bandit writes the list in order before the next callback (including
      # terminate on a final push). Wake an otherwise idle completed turn.
      if Enum.any?(t.batch, &elem(&1, 1)), do: send(self(), :flush_gemini_timing)
      pushed = match?({:push, _, _}, result) or match?({:stop, _, _, _, _}, result)
      if pushed, do: Process.put(__MODULE__, {t.socket, length(t.batch), []})
      t = %{t | dispatch: if(pushed, do: now())}
      put_elem(result, index, %{state | timing: t})
    end
  end

  def on_send(event, _measurements, _metadata, _) do
    case Process.get(__MODULE__) do
      {socket, n, samples} when n > 0 ->
        status = if List.last(event) == :send, do: "ok", else: "error"
        sample = {now(), status, depth(), pending(socket)}
        Process.put(__MODULE__, {socket, n - 1, [sample | samples]})

      _ ->
        :ok
    end
  end

  defp pending(nil), do: nil

  defp pending({transport, socket}) do
    case transport.getstat(socket) do
      {:ok, stats} -> stats[:send_pend]
      _ -> nil
    end
  catch
    _, _ -> nil
  end

  def flush(%{timing: %{batch: [_ | _]} = t} = state) do
    samples =
      case Process.delete(__MODULE__) do
        {_, _, samples} -> Enum.reverse(samples)
        nil -> []
      end

    timing = collect(Enum.reverse(t.batch), samples, %{t | batch: []})
    %{state | timing: timing}
  end

  def flush(state), do: state

  defp collect([], _, t), do: t
  defp collect([{:skip, nil} | rest], samples, t), do: collect(rest, Enum.drop(samples, 1), t)

  defp collect([{fields, report} | rest], samples, t) do
    {{sent, status, queue, pending}, tail} =
      case samples do
        [sample | tail] -> {sample, tail}
        [] -> {{nil, "unknown", nil, nil}, []}
      end

    count = t.count + 1

    row = [
      count,
      t.arrival - t.origin,
      t.dispatch && t.dispatch - t.origin,
      sent && sent - t.origin,
      status,
      t.queue,
      queue,
      pending | fields
    ]

    rows = if count > @limit, do: [row | tl(t.rows)], else: [row | t.rows]

    next =
      if report do
        deliver(report, %{
          origin_utc: t.utc,
          columns: @columns,
          frames: Enum.reverse(rows),
          dropped: max(count - @limit, 0)
        })

        %{t | count: 0, rows: []}
      else
        %{t | count: count, rows: rows}
      end

    collect(rest, tail, next)
  end

  defp deliver(report, timing) do
    report.(timing)
  catch
    _, _ -> Logger.warning("Could not record Gemini Live turn")
  end

  defp audio_us(content) do
    case content["modelTurn"] || content["model_turn"] do
      %{"parts" => parts} when is_list(parts) ->
        Enum.reduce(parts, 0, fn
          part, total when is_map(part) and is_number(total) ->
            case duration(part["inlineData"] || part["inline_data"]) do
              nil -> nil
              us -> total + us
            end

          _, total ->
            total
        end)
        |> round_duration()

      _ ->
        0
    end
  end

  defp round_duration(nil), do: nil
  defp round_duration(us), do: round(us)

  # Gemini emits base64 mono PCM16. Count bytes without copying or decoding audio.
  defp duration(%{"data" => data} = inline) when is_binary(data) do
    case inline["mimeType"] || inline["mime_type"] do
      "audio/pcm" <> params ->
        with [_, digits] <- Regex.run(~r/;\s*rate=(\d{4,5})(?:;|$)/, params),
             rate when rate > 0 <- String.to_integer(digits),
             bytes = div(byte_size(data) * 3, 4) - padding(data),
             true <- bytes >= 0 and rem(bytes, 2) == 0 do
          bytes * 500_000 / rate
        else
          _ -> nil
        end

      "audio/" <> _ ->
        nil

      _ ->
        0
    end
  end

  defp duration(_), do: 0

  defp padding(data) do
    cond do
      String.ends_with?(data, "==") -> 2
      String.ends_with?(data, "=") -> 1
      true -> 0
    end
  end
end
