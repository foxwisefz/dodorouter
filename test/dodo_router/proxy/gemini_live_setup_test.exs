defmodule DodoRouter.Proxy.GeminiLiveSetupTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.GeminiLiveSetup

  defp capture(setup) do
    {json, flags} = GeminiLiveSetup.capture(setup)
    {Jason.decode!(json), flags}
  end

  test "replay config retains thinking and VAD but drops credentials and connection handles" do
    {body, []} =
      capture(%{
        "generation_config" => %{
          "thinking_config" => %{"thinking_level" => "HIGH"},
          "temperature" => 0,
          "private" => "secret"
        },
        "realtimeInputConfig" => %{
          "automaticActivityDetection" => %{"disabled" => false, "silenceDurationMs" => 350}
        },
        "sessionResumption" => %{"handle" => "secret"}
      })

    assert body["setup"] == %{
             "generationConfig" => %{
               "thinkingConfig" => %{"thinkingLevel" => "HIGH"},
               "temperature" => 0
             },
             "realtimeInputConfig" => %{
               "automaticActivityDetection" => %{"disabled" => false, "silenceDurationMs" => 350}
             }
           }
  end

  test "retains ordered text parts, including whitespace, and retains configured tools" do
    setup = %{
      "systemInstruction" => %{
        "role" => "system",
        "parts" => [
          %{"inlineData" => %{"data" => "media"}},
          %{"text" => "  Hello!", "extra" => "unused"},
          %{"text" => ""},
          %{"text" => "\n"}
        ]
      },
      "tools" => [%{"functionDeclarations" => []}],
      "sessionResumption" => %{"handle" => "handle"}
    }

    parts = [%{"text" => "  Hello!"}, %{"text" => "\n"}]

    assert capture(setup) ==
             {%{
                "setup" => %{
                  "systemInstruction" => %{"parts" => parts},
                  "tools" => setup["tools"]
                }
              }, []}
  end

  test "keeps complete tool groups within the tool byte budget" do
    small = %{"name" => "lookup"}
    huge = %{"name" => "other", "description" => String.duplicate("x", 65_536)}

    {body, flags} =
      capture(%{
        "tools" => [%{"functionDeclarations" => [small]}, %{"functionDeclarations" => [huge]}]
      })

    assert flags == ["gemini_tools_truncated"]
    assert body["setup"]["tools"] == [%{"functionDeclarations" => [small]}]
  end

  test "omits connection credentials from MCP server declarations" do
    for {servers, http} <- [
          {"mcpServers", "streamableHttpTransport"},
          {"mcp_servers", "streamable_http_transport"}
        ] do
      tool = %{
        servers => [
          %{
            "name" => "calendar",
            http => %{
              "url" => "https://example.org/?key=private",
              "headers" => %{"Authorization" => "Bearer private"},
              "timeout" => "10s"
            }
          }
        ]
      }

      {body, []} = capture(%{"tools" => [tool]})

      assert body["setup"]["tools"] == [
               %{servers => [%{"name" => "calendar", http => %{"timeout" => "10s"}}]}
             ]
    end
  end

  test "keeps the empty setup marker when there are no text parts" do
    for instruction <- [
          nil,
          %{},
          %{"parts" => nil},
          %{"parts" => [%{"text" => ""}, %{"fileData" => %{}}]}
        ] do
      assert capture(%{"system_instruction" => instruction}) == {%{"setup" => %{}}, []}
    end
  end

  test "flags only text omitted beyond the shared byte or part limits" do
    max_bytes = 64 * 1024
    max_parts = 128
    flag = "gemini_system_instruction_truncated"
    full_text = String.duplicate("a", max_bytes)
    full_parts = List.duplicate(%{"text" => "a"}, max_parts)

    for {sent, saved, flags} <- [
          {[%{"text" => full_text}], [%{"text" => full_text}], []},
          {full_parts ++ [%{"text" => ""}], full_parts, []},
          {full_parts ++ [%{"text" => "more"}], full_parts, [flag]},
          {[%{"text" => "abc"}, %{"text" => String.duplicate("x", max_bytes - 4) <> "🌍"}],
           [%{"text" => "abc"}, %{"text" => String.duplicate("x", max_bytes - 4)}], [flag]}
        ] do
      assert capture(%{"systemInstruction" => %{"parts" => sent}}) ==
               {%{"setup" => %{"systemInstruction" => %{"parts" => saved}}}, flags}
    end
  end
end
