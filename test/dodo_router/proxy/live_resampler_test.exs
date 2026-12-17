defmodule DodoRouter.Proxy.LiveResamplerTest do
  use ExUnit.Case, async: true
  alias DodoRouter.Proxy.LiveResampler

  defp pcm(samples), do: for(sample <- samples, into: <<>>, do: <<sample::little-signed-16>>)

  test "interpolates at thirds across packet boundaries and holds just the last pending sample" do
    {state, first} = LiveResampler.push(nil, pcm([-300, 0]))
    assert first == pcm([-300, -100])
    assert LiveResampler.push(state, "") == {state, ""}
    {state, second} = LiveResampler.push(state, pcm([300]))
    assert second == pcm([100, 300])
    assert LiveResampler.flush(state) == ""
    {state, third} = LiveResampler.push(state, pcm([0]))
    assert third == pcm([100])
    assert LiveResampler.flush(state) == pcm([0])
    assert LiveResampler.flush(nil) == ""
  end

  test "uneven packets give bit-identical audio to a single continuous stream" do
    samples = Enum.take(Stream.cycle([-32768, 32767, -2, 7, -17]), 1600)
    {state, output} = LiveResampler.push(nil, pcm(samples))
    assert byte_size(output) == 2399 * 2
    assert byte_size(output <> LiveResampler.flush(state)) == 2400 * 2

    for size <- [1, 2, 3, 41, 127, 320] do
      {chunks, last} =
        Enum.map_reduce(Enum.chunk_every(samples, size), nil, fn chunk, acc ->
          {next, bytes} = LiveResampler.push(acc, pcm(chunk))
          {bytes, next}
        end)

      assert IO.iodata_to_binary(chunks) == output
      assert last == state
    end
  end
end
