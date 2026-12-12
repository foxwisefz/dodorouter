defmodule DodoRouter.Traces.ExperimentTest do
  use DodoRouter.DataCase, async: true

  alias DodoRouter.{
    AccountsFixtures,
    Agents.Principal,
    LogsFixtures,
    MCP.Tools,
    ProvidersFixtures,
    RoutersFixtures
  }

  test "paid runs are revisitable only with the complete router grant" do
    user = AccountsFixtures.user_fixture()
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user)

    log =
      LogsFixtures.log_with_session(a, "kids", %{
        request_body: Jason.encode!(%{messages: [%{role: "user", content: "Story"}]})
      })

    p = Principal.from_oauth(%{scope: ["logs:read", "evals:write"]}, user)

    args = %{
      "session_id" => "kids",
      "log_ids" => [log.id],
      "provider_key_id" => key.id,
      "model" => "test-model",
      "name" => "Short answer",
      "system_prompt" => "hidden prompt"
    }

    assert {:error, _} = Tools.call(p, "fork_session", Map.put(args, "mode", "invalid"))
    assert {:ok, %{experiment_id: id}, _} = Tools.call(p, "fork_session", args)
    assert {:ok, %{experiments: [row]}, _} = Tools.call(p, "list_experiments", %{})
    assert row.name == "Short answer" and row.id == id
    assert {:ok, %{result: saved}, _} = Tools.call(p, "get_experiment", %{"id" => id})
    refute Jason.encode!(saved) =~ "hidden prompt"
    assert hd(saved["comparisons"])["original_id"] == log.id
    restricted = Principal.from_oauth(%{scope: ["logs:read", "router:" <> b.id]}, user)
    assert {:ok, %{experiments: []}, _} = Tools.call(restricted, "list_experiments", %{})
    assert {:error, _} = Tools.call(restricted, "get_experiment", %{"id" => id})
  end
end
