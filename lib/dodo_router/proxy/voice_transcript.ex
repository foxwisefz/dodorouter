defmodule DodoRouter.Proxy.VoiceTranscript do
  @moduledoc "Bounded, per-speaker transcript fragments for a realtime voice turn."

  @speaker_limit 64 * 1024

  def append(transcript, speaker, text) when is_binary(text) and text != "" do
    {chunks, bytes, truncated?} = Map.get(transcript, speaker, {[], 0, false})

    if truncated? do
      transcript
    else
      remaining = @speaker_limit - bytes
      clip? = byte_size(text) > remaining
      fragment = if clip?, do: String.byte_slice(text, 0, remaining), else: text
      # A small transcript can share its decoded source binary with a large audio frame.
      chunks = [:binary.copy(fragment) | chunks]
      Map.put(transcript, speaker, {chunks, bytes + byte_size(fragment), clip?})
    end
  end

  def append(transcript, _speaker, _text), do: transcript

  def finish(transcript) do
    {entries, flags} =
      Enum.map_reduce(transcript, [], fn {speaker, {chunks, _bytes, truncated?}}, flags ->
        text = chunks |> Enum.reverse() |> IO.iodata_to_binary()
        flags = if truncated?, do: [speaker <> "_transcript_truncated" | flags], else: flags
        {{speaker, text}, flags}
      end)

    {Map.new(entries), flags}
  end
end
