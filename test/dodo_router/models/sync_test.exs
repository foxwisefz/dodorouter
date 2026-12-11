defmodule DodoRouter.Models.SyncTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.Models.Sync

  test "sync imports direct Google prices from the models.dev v2 feed" do
    live = %{
      "type" => "realtime",
      "modalities" => %{"input" => ["text", "audio/pcm"], "output" => ["audio/pcm"]},
      "cost" => %{
        "audio" => %{"output" => %{"price" => 12}},
        "text" => %{"output" => %{"price" => 4.5}}
      }
    }

    Req.Test.stub(__MODULE__, fn conn ->
      assert conn.host == "models.dev"
      assert conn.request_path == "/experimental/v2.0/api.json"

      Req.Test.json(conn, %{
        "google" => %{
          "id" => "google",
          "models" => %{
            "gemini-3.8-live" => live,
            "gemini-4-live" => live,
            "embedding-test" => %{"type" => "embedding"}
          }
        }
      })
    end)

    assert {:ok, _} = Sync.sync_from_models_dev(plug: {Req.Test, __MODULE__})

    for id <- ["gemini-3.8-live", "gemini-4-live"] do
      model = DodoRouter.Models.get_model_by_id("google", id)
      assert model.supports_audio_input and model.supports_audio_output
      assert Decimal.equal?(model.audio_output_price_per_million, 12)
      assert Decimal.equal?(model.output_price_per_million, "4.5")
    end

    refute DodoRouter.Models.get_model_by_id("google", "embedding-test")
  end

  describe "dodo_slug_for/1" do
    test "maps models.dev provider keys to adapter slugs" do
      # models.dev keys Moonshot under "moonshotai" — mapping it as
      # "moonshot" silently dropped every Kimi model from the catalog
      assert Sync.dodo_slug_for("moonshotai") == "moonshot"
      assert Sync.dodo_slug_for("zai") == "zai"
      assert Sync.dodo_slug_for("anthropic") == "anthropic"
    end

    test "coding plans map to their provider-key slugs" do
      assert Sync.dodo_slug_for("kimi-code-plan-global") == "moonshot_coding"
      assert Sync.dodo_slug_for("zai-coding-plan") == "zai_coding"
    end

    test "unmapped keys are dropped" do
      assert Sync.dodo_slug_for("moonshotai-cn") == nil
      assert Sync.dodo_slug_for("some-unknown-provider") == nil
    end
  end

  describe "missing_upstream_keys/1" do
    test "reports mapped keys absent from the models.dev payload" do
      payload = %{"anthropic" => %{}, "moonshotai" => %{}}

      missing = Sync.missing_upstream_keys(payload)

      assert "openai" in missing
      refute "anthropic" in missing
      refute "moonshotai" in missing
    end
  end
end
