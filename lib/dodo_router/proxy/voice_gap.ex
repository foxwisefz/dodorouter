defmodule DodoRouter.Proxy.VoiceGap do
  @moduledoc "Infer full-duplex response boundaries without changing continuous PCM playout."

  # Zero-valued PCM is transport padding. Preserve even quiet nonzero samples.
  def silent?(pcm), do: zero?(pcm)
  defp zero?(<<0::256, rest::binary>>), do: zero?(rest)
  defp zero?(<<0, rest::binary>>), do: zero?(rest)
  defp zero?(pcm), do: pcm == <<>>

  def audio(state, data, kind) do
    with {:ok, pcm} when rem(byte_size(pcm), 2) == 0 <- Base.decode64(data, padding: false) do
      state = if silent?(pcm), do: state, else: arm(state, kind)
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
