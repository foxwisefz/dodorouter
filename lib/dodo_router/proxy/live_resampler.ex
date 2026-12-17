defmodule DodoRouter.Proxy.LiveResampler do
  @moduledoc """
  Streaming linear interpolation from 16 kHz to 24 kHz mono PCM16LE.
  Retain the phase and last sample across WebSocket frames. At absolute
  input positions 0, 2/3, 4/3, 2, ... emit as soon as both endpoints exist.
  """

  @opaque state :: nil | {:even | :odd, integer()}

  @spec push(state(), binary()) :: {state(), binary()}
  def push(state, pcm) when rem(byte_size(pcm), 2) == 0, do: convert(state, pcm, <<>>)

  defp convert(state, <<>>, acc), do: {state, acc}

  defp convert(nil, <<a::little-signed-16, rest::binary>>, acc),
    do: convert({:even, a}, rest, <<acc::binary, a::little-signed-16>>)

  defp convert({:even, a}, <<b::little-signed-16, rest::binary>>, acc) do
    sample = div(a + 2 * b, 3)
    convert({:odd, b}, rest, <<acc::binary, sample::little-signed-16>>)
  end

  defp convert({:odd, b}, <<c::little-signed-16, rest::binary>>, acc) do
    sample = div(2 * b + c, 3)
    convert({:even, c}, rest, <<acc::binary, sample::little-signed-16, c::little-signed-16>>)
  end

  @doc "Hold the last value for a pending interpolation at stream end. Restart with nil."
  @spec flush(state()) :: binary()
  def flush({:odd, b}), do: <<b::little-signed-16>>
  def flush(_), do: <<>>
end
