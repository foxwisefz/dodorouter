defmodule DodoRouterWeb.ExperimentDecisionTest do
  use ExUnit.Case, async: true
  alias DodoRouterWeb.ExperimentDecision

  test "reports leading scores only for complete comparisons" do
    assert {"2 of 3 scored", "Incomplete comparison", _} =
             ExperimentDecision.score_summary([{"A", 3}, {"B", 5}, {"C", nil}], 5)

    assert {_, "Tied at 91/100", _} =
             ExperimentDecision.score_summary([{"A", 91}, {"B", 91}], 100)

    assert {_, "B scored highest", _} = ExperimentDecision.score_summary([{"A", 3}, {"B", 5}], 5)
  end
end
