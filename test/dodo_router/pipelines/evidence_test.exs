defmodule DodoRouter.Pipelines.EvidenceTest do
  use DodoRouter.DataCase, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias DodoRouter.{
    AccountsFixtures,
    Agents.Principal,
    MCP.Tools,
    Pipelines.Experiment,
    Pipelines.Run,
    Pipelines.Trials,
    RoutersFixtures
  }

  defp sample(scenario, variant, ms, cost, score) do
    %{
      "scenario" => scenario,
      "variant" => variant,
      "status" => "completed",
      "elapsed_ms" => ms,
      "cost_usd" => cost,
      "ratings" => if(score, do: [%{"source" => "human", "score" => score}], else: [])
    }
  end

  defp evidence(rows, opts \\ []) do
    [_, challenger] = Trials.summary(rows, opts)
    challenger["evidence"]
  end

  test "considers only paired observations and never awards unmatched decisions" do
    base = sample(1, 0, 250, 0.01, 3)
    challenger = sample(1, 1, 100, 0.005, 4)
    pair = [base, challenger]

    assert %{
             "recommendation" => "consider",
             "scores" => 1,
             "choices" => 0,
             "wait" => %{"delta" => -150.0}
           } = evidence(pair)

    assert %{"recommendation" => "incomplete"} = evidence(pair, status: "failed")
    assert %{"recommendation" => "incomplete"} = evidence(pair, cases: 2)

    assert %{"recommendation" => "tie"} =
             evidence(pair ++ [sample(2, 0, 99, 0.05, 5), sample(2, 1, 20, 0.01, 4)])

    assert %{"recommendation" => "review"} =
             evidence(pair ++ [sample(2, 0, 99, 0.05, nil), sample(2, 1, 20, 0.01, 4)])

    assert %{
             "recommendation" => "incomplete",
             "matched" => 1,
             "wait" => %{"baseline" => 250.0, "pairs" => 1},
             "cost" => %{"challenger" => 0.005}
           } =
             evidence(
               pair ++
                 [
                   sample(2, 0, 99000, 0.05, 5),
                   %{sample(2, 1, 20, 0.01, 4) | "status" => "failed"}
                 ]
             )
  end

  test "a missing speech observation cannot masquerade as a faster response" do
    rows =
      [sample(1, 0, 400, 1, 2), sample(1, 1, 200, 0.5, 4)]
      |> Enum.map(&Map.put(&1, "first_audio_ms", if(&1["variant"] == 0, do: 80)))

    assert %{
             "recommendation" => "measure",
             "wait" => %{"pairs" => 0, "metric" => "first_audio_ms", "delta" => nil}
           } = evidence(rows, speech: true)

    [a, b] = rows

    assert %{"recommendation" => "tradeoff", "wait" => %{"pairs" => 1, "delta" => 20.0}} =
             evidence([a, %{b | "first_audio_ms" => 100}], speech: true)
  end

  test "ties and unreviewed cases never invite a routing change" do
    for {score, headline} <- [{nil, "More pairs need a verdict"}, {3, "No clear preference"}] do
      rows =
        [sample(1, 0, 400, 1, 3), sample(1, 1, 200, 0.5, score)]
        |> Enum.map(&Map.merge(&1, %{"id" => Ecto.UUID.generate(), "name" => "Writer"}))

      exp = %{"summary" => Trials.summary(rows), "definition" => %{}}
      html = render_component(&DodoRouterWeb.TrafficStudy.results/1, exp: exp, audio: false)
      assert html =~ headline
      assert html =~ "1 measured pair"
      refute html =~ "routing-draft"
    end
  end

  test "blind choices override scores and MCP exposes the same evidence only on reveal" do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)

    exp =
      Repo.insert!(%Experiment{
        router_id: router.id,
        source_router_ids: [router.id],
        name: "Voice",
        definition: %{},
        status: "completed"
      })

    for v <- [0, 1] do
      Repo.insert!(%Run{
        experiment_id: exp.id,
        scenario: 1,
        variant: v,
        name: "Model #{v}",
        label: "Take #{v}",
        status: "completed",
        ratings: [
          %{"source" => "human", "score" => 2 + v},
          %{"source" => "preference", "choice" => if(v == 0, do: "preferred", else: "other")}
        ],
        stages: [
          %{
            "execution_id" => Ecto.UUID.generate(),
            "elapsed_ms" => 100,
            "cost_usd" => 0.01,
            "type" => "text"
          }
        ]
      })
    end

    principal = Principal.from_oauth(%{scope: ~w(evals:read logs:read logs:read_bodies)}, user)

    for name <- ~w(get_pipeline_results compare_pipeline_runs) do
      args = %{"experiment_id" => exp.id}
      assert {:ok, blind, _} = Tools.call(principal, name, args)
      refute Map.has_key?(blind, "summary")
      assert Enum.all?(blind["runs"], &(&1["completed_stages"] == 1))
      assert {:ok, result, _} = Tools.call(principal, name, Map.put(args, "reveal", true))

      assert [
               _,
               %{
                 "losses" => 1,
                 "evidence" => %{"choices" => 1, "scores" => 0, "recommendation" => "keep"}
               }
             ] = result["summary"]
    end
  end
end
