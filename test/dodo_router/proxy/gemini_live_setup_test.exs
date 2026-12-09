defmodule DodoRouter.Proxy.GeminiLiveSetupTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Proxy.GeminiLiveSetup

  defp capture(setup) do
    {json, flags} = GeminiLiveSetup.capture(setup)
    {Jason.decode!(json), flags}
  end

  test "retains ordered text parts, including whitespace, and discards other setup fields" do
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
    assert capture(setup) == {%{"setup" => %{"systemInstruction" => %{"parts" => parts}}}, []}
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
