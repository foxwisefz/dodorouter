defmodule DodoRouter.Proxy.VoiceGap do
  @moduledoc "Infer full-duplex response boundaries without changing continuous PCM playout."

  # Duplex emits low-level startup noise. Check the whole PCM16 frame
  # against a -54 dBFS RMS floor. Never filter the bytes sent to the caller.
  def padding?(pcm, %{__struct__: DodoRouter.Proxy.GeminiDuplex}) do
    quiet?(pcm, div(byte_size(pcm), 2) * 64 * 64)
  end

  def padding?(pcm, _), do: silent?(pcm)

  defp quiet?(_, left) when left < 0, do: false
  defp quiet?(<<0::256, rest::binary>>, left), do: quiet?(rest, left)

  defp quiet?(<<sample::little-signed-16, rest::binary>>, left),
    do: quiet?(rest, left - sample * sample)

  defp quiet?(pcm, _), do: pcm == <<>>

  def silent?(pcm), do: zero?(pcm)
  defp zero?(<<0::256, rest::binary>>), do: zero?(rest)
  defp zero?(<<0, rest::binary>>), do: zero?(rest)
  defp zero?(pcm), do: pcm == <<>>

  def audio(state, data, kind) do
    with {:ok, pcm} when rem(byte_size(pcm), 2) == 0 <- Base.decode64(data, padding: false) do
      state = if padding?(pcm, state), do: state, else: arm(state, kind)
      blob = %{"mimeType" => "audio/pcm;rate=24000", "data" => data}

      {:ok, state, [],
       [%{"serverContent" => %{"modelTurn" => %{"parts" => [%{"inlineData" => blob}]}}}]}
    else
      _ -> :error
    end
  end

  def arm(state, kind) do
    if state.timer, do: Process.cancel_timer(state.timer)
    %{state | timer: :erlang.start_timer(900, self(), kind)}
  end
end
