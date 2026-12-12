Code.require_file("dodo_replay.ex", __DIR__)
Code.require_file("walkbot_adapter.ex", __DIR__)

try do
  IO.read(:stdio, :eof)
  |> JSON.decode!()
  |> WalkbotAdapter.replay!()
  |> JSON.encode!()
  |> IO.puts()
rescue
  e in ArgumentError ->
    IO.puts(:stderr, Exception.message(e))
    System.halt(1)
end
