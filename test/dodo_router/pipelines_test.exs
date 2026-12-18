defmodule DodoRouter.PipelinesTest do
  use DodoRouter.DataCase, async: false

  alias DodoRouter.{
    AccountsFixtures,
    Agents.Principal,
    MCP.Tools,
    ProvidersFixtures,
    RoutersFixtures,
    Pipelines,
    Accounts.Scope
  }

  setup do
    user = AccountsFixtures.user_fixture()
    {router, _} = RoutersFixtures.router_fixture(user)
    writer = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    speech = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "elevenlabs"})
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    Req.default_options(plug: {Req.Test, __MODULE__}, retry: false)

    writers =
      for model <- ~w(kimi-k3 kimi-k3.1-pro gemini-4-carbon),
          do: %{
            "provider_key_id" => writer.id,
            "model" => model,
            "usd_per_million_input_tokens" => 1,
            "usd_per_million_output_tokens" => 2
          }

    definition = %{
      "name" => "Story",
      "input" => "Tell a tale",
      "template" => "storytelling",
      "writers" => writers,
      "max_cost_usd" => 5,
      "speech" => %{
        "provider_key_id" => speech.id,
        "model" => "eleven_flash_v2_5",
        "voice" => "reader",
        "voices" => %{"Fox" => "fox"}
      }
    }

    principal =
      Principal.from_oauth(
        %{scope: ~w(evals:read evals:write logs:read logs:read_bodies logs:read_audio)},
        user
      )

    %{scope: Scope.for_user(user), ids: [router.id], principal: principal, d: definition}
  end

  test "one call shares three stories across six blind WAVs", c do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      if String.contains?(conn.request_path, "text-to-speech") do
        conn
        |> Plug.Conn.put_resp_content_type("audio/pcm")
        |> Plug.Conn.send_resp(200, :binary.copy("a", 16000))
      else
        send(parent, :write)

        Req.Test.json(conn, %{
          choices: [%{message: %{content: "Narrator: Hello\nFox: Hi"}}],
          usage: %{prompt_tokens: 12, completion_tokens: 14}
        })
      end
    end)

    assert {:ok, %{id: id}, _} =
             Tools.call(c.principal, "run_pipeline_experiment", %{"definition" => c.d})

    result = wait_for_result(c, id, 200)
    assert result["status"] == "completed", inspect(result)
    assert Enum.map(result["runs"], & &1["label"]) == ~w(A B C D E F)
    for _ <- 1..3, do: assert_received(:write)
    refute_received :write

    for run <- result["runs"] do
      refute run["name"]
      assert is_integer(run["first_audio_ms"])
      assert {:ok, <<"RIFF", _::binary>>} = Pipelines.audio(c.scope, c.ids, id, run["id"])
    end

    run_id = hd(result["runs"])["id"]

    assert {:error, _} =
             Pipelines.audio(Scope.for_user(AccountsFixtures.user_fixture()), c.ids, id, run_id)

    assert {:ok, _} = Pipelines.rate(c.scope, c.ids, id, run_id, 5, "Excellent", "human")
    params = %{"experiment_id" => id, "run_id" => run_id}

    assert {:ok, {:audio, <<"RIFF", _::binary>>, _}, _} =
             Tools.call(c.principal, "get_pipeline_artifact", params)

    assert {:ok, _, _} = Tools.call(c.principal, "rate_pipeline_run", Map.put(params, "score", 3))

    assert {:ok, comparison, _} =
             Tools.call(c.principal, "compare_pipeline_runs", %{"experiment_id" => id})

    first = hd(comparison["runs"])
    refute Map.has_key?(first, "output")
    assert Enum.sort(Enum.map(first["ratings"], & &1["source"])) == ["automated", "human"]
    assert {:ok, revealed} = Pipelines.get(c.scope, c.ids, id, true)
    assert Enum.any?(hd(revealed["runs"])["ratings"], &(&1["score"] == 5))

    assert revealed["runs"]
           |> Enum.map(&hd(&1["stages"])["execution_id"])
           |> Enum.uniq()
           |> length() == 3
  end

  test "preflight rejects over-budget combinations before starting", c do
    assert {:error, msg} = Pipelines.run(c.scope, hd(c.ids), %{c.d | "max_cost_usd" => 0.00001})
    assert msg =~ "budget"
    assert Pipelines.list(c.scope, c.ids) == []
  end

  test "cancellation prevents further dispatch and keeps a draft reusable", c do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      send(parent, {:dispatch, self()})

      receive do
        :resume -> Req.Test.json(conn, %{choices: [%{message: %{content: "Hi"}}]})
      after
        3000 -> raise "expected cancellation"
      end
    end)

    {:ok, draft} = Pipelines.create(c.scope, hd(c.ids), Map.put(c.d, "concurrency", 1))
    {:ok, job} = Pipelines.rerun(c.scope, c.ids, draft.id)
    assert draft.id != job.id
    assert_receive {:dispatch, pid}, 1000
    monitor = Process.monitor(pid)
    assert {:ok, %{status: "cancelled"}} = Pipelines.cancel(c.scope, c.ids, job.id)
    send(pid, :resume)
    assert_receive {:DOWN, ^monitor, :process, ^pid, _}, 1000
    refute_receive {:dispatch, _}, 150
    {:ok, result} = Pipelines.get(c.scope, c.ids, job.id, true)
    assert Enum.all?(result["runs"], &(&1["status"] == "cancelled"))
    assert {:ok, %{"status" => "draft"}} = Pipelines.get(c.scope, c.ids, draft.id, true)
  end

  defp wait_for_result(c, id, n) do
    {:ok, result} = Pipelines.get(c.scope, c.ids, id, false)

    if result["status"] == "running" and n > 0 do
      Process.sleep(20)
      wait_for_result(c, id, n - 1)
    else
      result
    end
  end
end
