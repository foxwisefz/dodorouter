defmodule DodoRouter.Proxy.OpenAIRealtimeToolsTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.OpenAIRealtimeTools

  test "keeps identifiers when a tool schema, argument or result exceeds the byte budget" do
    large = String.duplicate("🌩", 20_000)
    tool = %{"type" => "function", "name" => "weather"}
    options = %{"tools" => [Map.put(tool, "parameters", %{"description" => large})]}

    assert {%{"tools" => [^tool]}, ["realtime_tools_truncated"]} =
             OpenAIRealtimeTools.options(options)

    call = %{"type" => "function_call", "call_id" => "c", "name" => "weather"}

    assert {[^call], ["realtime_tools_truncated"]} =
             OpenAIRealtimeTools.calls([Map.put(call, "arguments", large)])

    result = %{"type" => "function_call_output", "call_id" => "c"}

    assert {^result, ["realtime_tools_truncated"]} =
             OpenAIRealtimeTools.result(Map.put(result, "output", large))
  end

  test "limits the number of retained calls and excludes adjacent media" do
    call = %{"type" => "function_call", "name" => "weather"}

    output = [
      %{"type" => "message", "content" => [%{"audio" => "media"}]} | List.duplicate(call, 130)
    ]

    assert {items, ["realtime_tools_truncated"]} = OpenAIRealtimeTools.calls(output)
    assert items == List.duplicate(call, 128)
  end
end
