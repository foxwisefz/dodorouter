defmodule DodoRouter.Routers.Proposal do
  @moduledoc "Reconstruct an experiment decision at confirmation and freeze the paired evidence."
  alias DodoRouter.Pipelines.Trials
  alias DodoRouter.Routers.RoutingVersion

  def review(scope, ids, id, run) do
    with {:ok, %{baseline: live, draft: draft, proposal: p}} <- Trials.draft(scope, ids, id, run) do
      evidence =
        p["summary"]
        |> Enum.find(&(&1["variant"] == p["variant"]))
        |> Map.take(~w(name paired wins ties losses evidence))

      {:ok,
       %{
         baseline: live,
         draft: draft,
         id: id,
         run: run,
         evidence: evidence,
         warnings: p["warnings"]
       }}
    end
  end

  def publish(scope, ids, review) do
    case review(scope, ids, review.id, review.run) do
      {:ok, ^review} ->
        RoutingVersion.publish_with_version(scope, review.baseline, review.draft,
          source: "experiment",
          source_id: review.id,
          source_run_id: review.run,
          evidence: review.evidence
        )

      _ ->
        {:error, :stale}
    end
  end
end
