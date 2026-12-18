defmodule DodoRouter.Pipelines.TrialsTest do
  use DodoRouter.DataCase, async: false
  alias DodoRouter.Pipelines.Trials

  test "pairs human verdicts only within the same scenario" do
    rows =
      for {scenario, variant, score} <- [{1, 0, 2}, {1, 1, 4}, {2, 0, 5}, {2, 1, nil}] do
        %{
          "scenario" => scenario,
          "variant" => variant,
          "status" => "completed",
          "name" => "writer",
          "id" => Ecto.UUID.generate(),
          "elapsed_ms" => 100,
          "cost_usd" => 0.01,
          "ratings" => [
            %{"source" => "automated", "score" => 5}
            | if(score, do: [%{"source" => "human", "score" => score}], else: [])
          ]
        }
      end

    assert [
             %{"wins" => 0},
             %{"wins" => 1, "paired" => 1, "rating" => 4.0, "mean_first_audio_ms" => nil}
           ] = Trials.summary(rows)
  end
end
