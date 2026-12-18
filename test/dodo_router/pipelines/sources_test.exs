defmodule DodoRouter.Pipelines.SourcesTest do
  use DodoRouter.DataCase, async: true
  import DodoRouter.AccountsFixtures
  import DodoRouter.RoutersFixtures
  import DodoRouter.ProvidersFixtures
  alias DodoRouter.Accounts.Scope
  alias DodoRouter.Logs.RequestLog
  alias DodoRouter.Pipelines.Sources

  setup do
    user = user_fixture()
    {router, _} = router_fixture(user)
    {speech, _} = router_fixture(user)
    writer_key = provider_key_fixture(user, %{provider_slug: "openai"})
    speech_key = provider_key_fixture(user, %{provider_slug: "elevenlabs"})
    step = Ecto.UUID.generate()

    writer =
      %RequestLog{
        router_id: router.id,
        request_id: Ecto.UUID.generate(),
        inserted_at: DateTime.utc_now(),
        status: "fallback",
        final_provider: "openai",
        final_model: "writer",
        session_id: "story",
        call_type: "completion",
        request_headers:
          Jason.encode!([["x-dodo-span-id", "writing"], ["authorization", "secret"]]),
        attempted_steps: [
          %{"status" => "error"},
          %{
            "status" => "success",
            "step_id" => step,
            "provider_key_id" => writer_key.id,
            "reasoning_effort" => "high",
            "outbound_body" => "secret"
          }
        ],
        request_body:
          Jason.encode!(%{
            messages: [
              %{role: "system", content: "secret"},
              %{role: "user", content: "Start"},
              %{role: "assistant", content: "Once"},
              %{role: "user", content: [%{type: "text", text: "Go on"}]}
            ]
          })
      }
      |> Repo.insert!()

    audio = %RequestLog{
      router_id: speech.id,
      status: "success",
      final_provider: "elevenlabs",
      final_model: "eleven_flash_v2_5",
      session_id: "story",
      call_type: "speech",
      attempted_steps: [%{"status" => "success", "provider_key_id" => speech_key.id}],
      request_body:
        Jason.encode!(%{input: "secret", voice: "Max", voice_settings: %{speed: 0.95}})
    }

    %{
      scope: Scope.for_user(user),
      ids: [router.id, speech.id],
      writer: writer,
      audio: audio,
      step: step,
      key: writer_key
    }
  end

  defp audio(log, parent \\ nil) do
    headers = if parent, do: Jason.encode!([["x-dodo-parent-span-id", parent]])

    Repo.insert!(%{
      log
      | request_id: Ecto.UUID.generate(),
        inserted_at: DateTime.utc_now(),
        request_headers: headers
    })
  end

  test "caps recent writer candidates before processing attempts and still loads explicit older IDs",
       c do
    rows =
      for i <- 1..250 do
        %{
          id: Ecto.UUID.generate(),
          request_id: Ecto.UUID.generate(),
          router_id: c.writer.router_id,
          inserted_at: DateTime.add(c.writer.inserted_at, i, :second),
          call_type: "completion",
          traffic_type: "proxy",
          status: "success",
          final_provider: "openai",
          final_model: "writer",
          request_body: "{}",
          attempted_steps: []
        }
      end

    Repo.insert_all(RequestLog, rows)
    assert {:ok, []} = Sources.discover(c.scope, c.ids, %{})

    assert {:ok, [%{"id" => id}]} =
             Sources.discover(c.scope, c.ids, %{"log_ids" => [c.writer.id]})

    assert id == c.writer.id
  end

  test "client effort and token limits take precedence over routing defaults", c do
    body =
      Jason.encode!(%{
        reasoning_effort: "low",
        max_tokens: 512,
        messages: [%{role: "user", content: "Tell me a story"}]
      })

    attempts = [
      %{
        "status" => "success",
        "provider_key_id" => c.key.id,
        "reasoning_effort" => "high",
        "max_tokens" => 2048
      }
    ]

    c.writer
    |> Ecto.Changeset.change(request_body: body, attempted_steps: attempts)
    |> Repo.update!()

    assert {:ok, [row]} = Sources.discover(c.scope, c.ids, %{})
    assert row["reasoning_effort"] == "low"
    assert {:ok, result} = Sources.load(c.scope, c.ids, c.writer.id, nil)
    assert result.writer["max_tokens"] == 512
    assert result.writer["reasoning_effort"] == "low"
    assert Enum.any?(result.source["warnings"], &String.contains?(&1, "client"))
  end

  test "prefers causal matches, preserves the exact served configuration and turns", c do
    parent = audio(c.audio, "writing")
    linked = audio(c.audio, c.writer.request_id)
    uncertain = audio(c.audio)

    filters = %{
      "session_id" => "story",
      "router_id" => c.writer.router_id,
      "step_id" => c.step,
      "model" => "writer",
      "log_ids" => [c.writer.id]
    }

    assert {:ok, [row]} = Sources.discover(c.scope, c.ids, filters)
    assert row["step_id"] == c.step
    assert row["preview"] == "Go on"
    refute Jason.encode!(row) =~ "secret"
    assert Enum.map(row["speech"], & &1["id"]) == [parent.id, linked.id, uncertain.id]
    assert {:ok, result} = Sources.load(c.scope, c.ids, c.writer.id, parent.id)
    assert result.source["router_ids"] == c.ids

    assert result.writer["history"] == [
             %{"role" => "user", "content" => "Start"},
             %{"role" => "assistant", "content" => "Once"}
           ]

    assert result.writer["reasoning_effort"] == "high"
    assert result.writer["system_prompt"] == "secret"
    assert result.writer["provider_key_id"] == c.key.id
    assert result.speech["voice_settings"] == %{"speed" => 0.95}
    assert {:ok, fallback} = Sources.load(c.scope, c.ids, c.writer.id, uncertain.id)
    assert [_ | _] = fallback.source["warnings"]
  end

  test "rechecks both ownership and reach, rejects unrelated audio and missing original keys",
       c do
    parent = audio(c.audio, "writing")
    unrelated = audio(%{c.audio | session_id: "other"}, "writing")
    assert {:ok, [%{"speech" => []}]} = Sources.discover(c.scope, [c.writer.router_id], %{})
    assert {:error, _} = Sources.load(c.scope, [c.writer.router_id], c.writer.id, parent.id)
    assert {:error, _} = Sources.load(c.scope, c.ids, c.writer.id, unrelated.id)
    assert {:error, _} = Sources.load(Scope.for_user(user_fixture()), c.ids, c.writer.id, nil)
    assert {:ok, %{speech: nil}} = Sources.load(c.scope, c.ids, c.writer.id, nil)
    Repo.delete!(c.key)
    assert {:error, _} = Sources.load(c.scope, c.ids, c.writer.id, nil)
    assert {:ok, []} = Sources.discover(c.scope, c.ids, %{})
  end

  test "invalid filters never broaden a search and unsupported inputs are excluded", c do
    for filter <- [
          %{"limit" => 51},
          %{"log_ids" => ["bad"]},
          %{"router_id" => "bad"},
          %{"session_id" => []}
        ],
        do: assert({:error, _} = Sources.discover(c.scope, c.ids, filter))

    for changes <- [
          %{traffic_type: "playground"},
          %{call_type: "tool_call"},
          %{status: "error"},
          %{request_body: "invalid"},
          %{
            request_body:
              Jason.encode!(%{messages: [%{role: "user", content: [%{type: "image"}]}]})
          }
        ] do
      c.writer |> Ecto.Changeset.change(changes) |> Repo.update!()
      assert {:ok, []} = Sources.discover(c.scope, c.ids, %{})

      Repo.reload!(c.writer)
      |> Ecto.Changeset.change(Map.take(c.writer, Map.keys(changes)))
      |> Repo.update!()
    end
  end
end
