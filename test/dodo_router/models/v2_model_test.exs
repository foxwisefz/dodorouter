defmodule DodoRouter.Models.V2ModelTest do
  use ExUnit.Case, async: true

  alias DodoRouter.Models.Sync

  test "reads base text rates, short-lived cache rates, and model capabilities" do
    model =
      Sync.parse_model("anthropic", "claude", %{
        "capabilities" => %{
          "tools" => %{"supported" => true},
          "reasoning" => %{"supported" => true, "effort" => ["low", "high"]},
          "structured_output" => true,
          "cache" => %{"explicit" => %{"ttl" => ["5m", "1h"]}}
        },
        "modalities" => %{"input" => ["text", "image/png", "image/jpeg", "application/pdf"]},
        "limit" => %{"context" => 200_000, "output" => 16_000},
        "cost" => %{
          "text" => %{
            "input" => %{
              "price" => 2,
              "cache" => %{"read" => 0.2, "write" => %{"1h" => 4, "5m" => 2.5}}
            },
            "output" => %{"price" => 10}
          }
        }
      })

    assert Decimal.equal?(model.input_price_per_million, 2)
    assert Decimal.equal?(model.output_price_per_million, 10)
    assert Decimal.equal?(model.cache_read_price_per_million, "0.2")
    assert Decimal.equal?(model.cache_write_price_per_million, "2.5")
    assert model.max_input_tokens == 200_000 and model.max_output_tokens == 16_000
    assert model.supports_response_schema and model.supports_function_calling
    assert model.supports_prompt_caching and model.supports_reasoning and model.supports_vision
    assert model.reasoning_efforts == ["low", "high"]
    assert model.metadata == %{"modalities" => %{"input" => ["text", "image", "pdf"]}}
  end

  test "leaves non-token charges unavailable and preserves explicit zero prices" do
    model =
      Sync.parse_model("google", "speech", %{
        "cost" => %{
          "audio" => %{
            "input" => %{"price" => 3, "unit" => "minute"},
            "output" => %{"price" => 0, "unit" => "token"}
          },
          "text" => %{"input" => %{"price" => 5, "unit" => "character"}}
        }
      })

    assert is_nil(model.audio_input_price_per_million)
    assert is_nil(model.input_price_per_million)
    assert Decimal.equal?(model.audio_output_price_per_million, 0)
    assert model.reasoning_efforts == []
  end
end
