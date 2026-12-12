defmodule DodoRouter.Proxy.GeminiAudioTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.GeminiAudio, as: Audio

  defp blob(data, rate \\ 16000),
    do: %{"mime_type" => "audio/pcm;rate=#{rate}", "data" => Base.encode64(data)}

  defp input(state, blob), do: Audio.forwarded(state, %{"realtimeInput" => %{"audio" => blob}})

  test "only the selected directions are retained" do
    for {mode, sides} <- [
          {nil, []},
          {"true", []},
          {"off", []},
          {"input", ["input"]},
          {"output", ["output"]},
          {"both", ["input", "output"]}
        ] do
      state =
        Audio.new(mode)
        |> Audio.forwarded(%{
          "realtime_input" => %{
            "media_chunks" => [%{"mime_type" => "image/png"}, blob("ab"), blob("cd")]
          }
        })
        |> Audio.received(%{
          "model_turn" => %{
            "parts" => [%{"text" => "omit"}, %{"inline_data" => blob("ef", 24000)}]
          }
        })

      {info, clips} = Audio.finish(state)
      assert info == Map.new(sides, &{&1, "saved"})
      assert length(clips) == length(sides)

      for clip <- clips do
        assert <<_::binary-size(24), rate::little-32, _::binary-size(16), pcm::binary>> = clip.wav
        assert {rate, pcm} == if(clip.side == "input", do: {16000, "abcd"}, else: {24000, "ef"})
      end

      assert {%{}, []} = Audio.finish(Audio.reset(state))
    end
  end

  test "unsupported, damaged or mixed-rate PCM stops capture until the next turn" do
    for bad <- [
          blob("x"),
          %{"mimeType" => "audio/ogg"},
          %{blob("aa") | "data" => "!"},
          blob("aa", 99999)
        ] do
      assert {%{"input" => "unavailable"}, []} =
               Audio.new("input") |> input(bad) |> input(blob("aa")) |> Audio.finish()
    end

    assert {%{"input" => "partial"}, [%{wav: <<_::binary-size(44), "aa">>}]} =
             Audio.new("input") |> input(blob("aa")) |> input(blob("bb", 24000)) |> Audio.finish()
  end

  test "per-turn cap preserves complete samples and socket budget survives reset" do
    size = 2 * 1024 * 1024
    chunk = blob(:binary.copy("a", size))
    state = Audio.new("input") |> input(blob("ab")) |> input(chunk)
    assert {%{"input" => "partial"}, [%{wav: wav}]} = Audio.finish(state)
    assert byte_size(wav) == size + 44
    assert Audio.reset(state).remaining == 32 * 1024 * 1024 - size

    assert {%{"input" => "unavailable"}, []} =
             %{state | remaining: 0} |> Audio.reset() |> input(blob("aa")) |> Audio.finish()
  end
end
