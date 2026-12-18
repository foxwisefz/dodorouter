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
    Req.Test.set_req_test_to_shared()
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

  def run(req) do
    if req.url.host == "api.elevenlabs.io" do
      Req.Plug.run(%{req | options: Map.put(req.options, :plug, {Req.Test, __MODULE__})})
    else
      send(__MODULE__, {:writer, self()})

      {:cont, state} =
        req.into.({:data, event("Fox: First! And")}, {req, Req.Response.new(status: 200)})

      receive do
        :continue -> :ok
      after
        2500 -> raise "speech did not begin while writing"
      end

      {:halt, state} =
        req.into.({:data, event(" second.\nNarrator: End.") <> "data: [DONE]\n\n"}, state)

      state
    end
  end

  defp event(text) do
    "data: " <>
      Jason.encode!(%{
        choices: [%{delta: %{content: text}}],
        usage: %{prompt_tokens: 12, completion_tokens: 14}
      }) <> "\n\n"
  end

  test "both takes get speech before the shared writer finishes, preserve speaker and report overlap",
       c do
    parent = self()

    Req.Test.stub(__MODULE__, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(parent, {:tts, conn.request_path, Jason.decode!(body)["text"]})
      Process.sleep(20)

      conn
      |> Plug.Conn.put_resp_content_type("audio/pcm")
      |> Plug.Conn.send_resp(200, :binary.copy("a", 480))
    end)

    Process.register(parent, __MODULE__)
    Req.default_options(retry: false, adapter: __MODULE__)

    d = put_in(c.d, ["speech", "interrupt_after_ms"], 4)
    d = %{d | "writers" => Enum.take(c.d["writers"], 1)}
    assert {:ok, %{id: id}} = Pipelines.run(c.scope, hd(c.ids), d)
    assert_receive {:writer, pid}, 1000
    assert_receive {:tts, "/v1/text-to-speech/fox/stream", "First!"}, 1000
    assert_receive {:tts, "/v1/text-to-speech/reader/stream", "First!"}, 1000
    Process.sleep(60)
    send(pid, :continue)
    result = wait_for_result(c, id, 200)
    assert result["status"] == "completed", inspect(result)
    assert_received {:tts, "/v1/text-to-speech/fox/stream", "And second."}
    assert_received {:tts, "/v1/text-to-speech/reader/stream", "End."}
    assert_received {:tts, "/v1/text-to-speech/reader/stream", "And second.\nEnd."}
    refute_received {:writer, _}
    refute_received {:tts, _, _}
    assert Enum.max_by(result["runs"], & &1["speech_queue_ms"])["speech_queue_ms"] >= 15

    for r <- result["runs"] do
      assert r["first_sentence_ms"] <= r["first_audio_ms"]
      assert r["first_audio_ms"] + r["speech_queue_ms"] < r["elapsed_ms"]
      assert r["writer_queue_ms"] >= 0
      assert r["discarded_ms"] == 6
      assert r["interrupt_after_ms"] == 4
      assert r["starvation_ms"] >= 30
      assert r["duration_ms"] in [20, 30]
      assert r["output"] == "First!\nAnd second.\nEnd."
    end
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

        conn
        |> Plug.Conn.put_resp_content_type("text/event-stream")
        |> Plug.Conn.send_resp(200, event("Narrator: Hello\nFox: Hi") <> "data: [DONE]\n\n")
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
