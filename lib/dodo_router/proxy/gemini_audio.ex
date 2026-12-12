defmodule DodoRouter.Proxy.GeminiAudio do
  @moduledoc "Opt-in PCM capture. Track each direction independently between Gemini turnComplete frames."

  @clip_limit 2 * 1024 * 1024
  @socket_limit 32 * 1024 * 1024
  @max_chunks 4096
  @empty %{started_at_ms: nil, rate: nil, chunks: [], count: 0, size: 0, clipped: false}

  def new(mode) when mode in ["input", "output", "both"] do
    sides = if mode == "both", do: ["input", "output"], else: [mode]
    %{tracks: Map.new(sides, &{&1, @empty}), remaining: @socket_limit}
  end

  def new(_), do: nil

  def reset(nil), do: nil

  def reset(state),
    do: %{state | tracks: Map.new(state.tracks, fn {side, _} -> {side, @empty} end)}

  def observing_output?(%{tracks: %{"output" => %{clipped: false}}}), do: true
  def observing_output?(_), do: false

  def forwarded(%{tracks: %{"input" => %{clipped: false}}} = state, msg) do
    case msg["realtimeInput"] || msg["realtime_input"] do
      %{"audio" => blob} ->
        append(state, "input", blob)

      %{} = input ->
        case input["mediaChunks"] || input["media_chunks"] do
          blobs when is_list(blobs) -> Enum.reduce(blobs, state, &append(&2, "input", &1))
          _ -> state
        end

      _ ->
        state
    end
  end

  def forwarded(state, _), do: state

  def received(%{tracks: %{"output" => %{clipped: false}}} = state, content) do
    case content["modelTurn"] || content["model_turn"] do
      %{"parts" => parts} when is_list(parts) ->
        for part when is_map(part) <- parts, reduce: state do
          acc -> append(acc, "output", part["inlineData"] || part["inline_data"])
        end

      _ ->
        state
    end
  end

  def received(state, _), do: state

  defp append(state, side, blob) when is_map(blob) do
    track = state.tracks[side]
    mime = blob["mimeType"] || blob["mime_type"]
    room = min(state.remaining, @clip_limit - track.size)

    cond do
      track.clipped or not is_binary(mime) or not String.starts_with?(mime, "audio/") ->
        state

      room == 0 or track.count >= @max_chunks ->
        clip(state, side)

      true ->
        with rate when is_integer(rate) <- rate(mime),
             true <- track.rate in [nil, rate],
             data when is_binary(data) and byte_size(data) <= 4 * div(@clip_limit + 2, 3) <-
               blob["data"],
             {:ok, pcm} when byte_size(pcm) > 0 and rem(byte_size(pcm), 2) == 0 <-
               Base.decode64(data, padding: false) do
          size = min(room, byte_size(pcm))
          chunk = if size < byte_size(pcm), do: :binary.copy(binary_part(pcm, 0, size)), else: pcm

          updated = %{
            track
            | started_at_ms: track[:started_at_ms] || System.system_time(:millisecond),
              chunks: [chunk | track.chunks],
              size: track.size + size,
              rate: rate,
              count: track.count + 1,
              clipped: size < byte_size(pcm)
          }

          %{
            state
            | tracks: Map.put(state.tracks, side, updated),
              remaining: state.remaining - size
          }
        else
          _ -> clip(state, side)
        end
    end
  end

  defp append(state, _, _), do: state

  defp clip(state, side), do: put_in(state, [:tracks, side, :clipped], true)

  defp rate(mime) do
    with [_, digits] <- Regex.run(~r/\Aaudio\/pcm;\s*rate=(\d{4,5})\z/, mime),
         rate when rate in 8000..48000 <- String.to_integer(digits) do
      rate
    else
      _ -> nil
    end
  end

  # Assemble on the ordered writer, off the WebSocket relay.
  def finish(nil), do: {%{}, []}

  def finish(state) do
    Enum.reduce(state.tracks, {%{}, []}, fn
      {_, %{size: 0, clipped: false}}, acc ->
        acc

      {side, %{size: 0}}, {info, clips} ->
        {Map.put(info, side, "unavailable"), clips}

      {side, track}, {info, clips} ->
        status = if track.clipped, do: "partial", else: "saved"

        {Map.put(info, side, status),
         [
           %{
             side: side,
             wav: wav(track),
             started_at_ms: track[:started_at_ms],
             duration_ms: round(track.size * 500 / track.rate)
           }
           | clips
         ]}
    end)
  end

  defp wav(%{size: size, rate: rate, chunks: chunks}) do
    header =
      <<"RIFF", size + 36::little-32, "WAVEfmt ", 16::little-32, 1::little-16, 1::little-16,
        rate::little-32, rate * 2::little-32, 2::little-16, 16::little-16, "data",
        size::little-32>>

    IO.iodata_to_binary([header | Enum.reverse(chunks)])
  end
end
