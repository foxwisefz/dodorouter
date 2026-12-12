defmodule DodoRouterWeb.SpeechControllerTest do
  use DodoRouterWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  alias DodoRouter.{AccountsFixtures, ProvidersFixtures, Repo, Routers, RoutersFixtures, Replays}
  alias DodoRouter.Logs.{RequestLog, VoiceClip}

  @params %{
    input: "Story time",
    voice: "voice-42",
    model: "eleven_flash_v2_5",
    response_format: "pcm"
  }

  setup do
    user = AccountsFixtures.user_fixture()
    {router, key} = RoutersFixtures.router_fixture(user)

    speech_key =
      ProvidersFixtures.provider_key_fixture(user, %{
        provider_slug: "elevenlabs",
        label: "Narrator"
      })

    old = Application.get_env(:dodo_router, :speech_req_options)
    Application.put_env(:dodo_router, :speech_req_options, plug: {Req.Test, __MODULE__})

    on_exit(fn ->
      if old,
        do: Application.put_env(:dodo_router, :speech_req_options, old),
        else: Application.delete_env(:dodo_router, :speech_req_options)
    end)

    %{
      user: user,
      router: router,
      key: key,
      speech_key: speech_key,
      path: "/r/#{router.slug}/v1/audio/speech"
    }
  end

  defp enable(ctx),
    do: Routers.update_router(ctx.router, %{speech_provider_key_id: ctx.speech_key.id})

  defp speech(ctx, params \\ @params) do
    ctx.conn
    |> put_req_header("authorization", "Bearer #{ctx.key}")
    |> put_req_header("x-session-id", "bedtime-42")
    |> put_req_header("x-dodo-span-id", "synth-1")
    |> put_req_header("content-type", "application/json")
    |> post(ctx.path, Jason.encode!(params))
  end

  test "router key cannot choose an unbound speech credential or use chat credentials", ctx do
    assert json_response(speech(ctx), 400)["error"]

    other =
      ProvidersFixtures.provider_key_fixture(AccountsFixtures.user_fixture(), %{
        provider_slug: "elevenlabs"
      })

    chat = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai"})

    for id <- [other.id, chat.id] do
      assert {:error, changeset} =
               Routers.update_router(ctx.router, %{speech_provider_key_id: id})

      assert changeset.errors[:speech_provider_key_id]
    end

    assert {:ok, _} = enable(ctx)
    assert json_response(speech(%{ctx | key: "invalid"}), 401)["error"]
    assert json_response(speech(ctx, %{@params | voice: "../wrong"}), 400)["error"]
    assert json_response(speech(ctx, Map.put(@params, :provider_key_id, other.id)), 400)["error"]
    assert json_response(speech(ctx, %{@params | response_format: "mp3"}), 400)["error"]

    assert {:ok, _} =
             Routers.update_router(Routers.get_router!(ctx.user, ctx.router.id), %{
               speech_provider_key_id: nil
             })

    assert json_response(speech(ctx), 400)["error"]
  end

  test "a speech connection appears on edit, outside the chat chain", ctx do
    conn = log_in_user(ctx.conn, ctx.user)
    {:ok, view, _} = live(conn, ~p"/routers/#{ctx.router.id}/edit")
    assert has_element?(view, "select[name='router[speech_provider_key_id]'] option", "Narrator")

    view
    |> form("#router-form", router: %{speech_provider_key_id: ctx.speech_key.id})
    |> render_submit()

    assert Routers.get_router!(ctx.user, ctx.router.id).speech_provider_key_id ==
             ctx.speech_key.id

    assert Replays.list_targets(ctx.user) == []
  end

  test "streams audio from the assigned key, records evidence and stores only opted-in waveform",
       ctx do
    assert {:ok, _} = enable(ctx)
    pcm = :binary.copy(<<1, 2>>, 24_000)

    Req.Test.stub(__MODULE__, fn upstream ->
      assert upstream.host == "api.elevenlabs.io"
      assert upstream.request_path == "/v1/text-to-speech/voice-42/stream"
      assert upstream.query_string == "output_format=pcm_24000"
      assert get_req_header(upstream, "xi-api-key") == ["test-api-key"]

      for key <- ~w(authorization x-session-id x-dodo-capture-audio x-dodo-span-id),
          do: assert(get_req_header(upstream, key) == [])

      {:ok, body, upstream} = read_body(upstream)
      assert Jason.decode!(body) == %{"text" => "Story time", "model_id" => "eleven_flash_v2_5"}

      upstream =
        upstream
        |> put_resp_header("character-cost", "5")
        |> put_resp_header("content-type", "audio/pcm")
        |> send_chunked(200)

      {:ok, upstream} = chunk(upstream, binary_part(pcm, 0, 1))
      {:ok, upstream} = chunk(upstream, binary_part(pcm, 1, 47_999))
      upstream
    end)

    conn = speech(ctx)
    assert response(conn, 200) == pcm
    assert Repo.aggregate(VoiceClip, :count) == 0
    log = Repo.one!(RequestLog)
    assert log.session_id == "bedtime-42"
    assert log.call_type == "speech"
    assert log.final_provider == "elevenlabs"
    assert log.final_model == "eleven_flash_v2_5"
    assert log.status == "success"
    assert is_integer(log.ttfb_ms) and log.ttfb_ms <= log.latency_ms
    assert log.request_headers =~ "synth-1"
    refute log.request_headers =~ ctx.key
    assert get_resp_header(conn, "x-request-id") == [log.request_id]

    assert %{
             "status" => "completed",
             "duration_ms" => 1000,
             "bytes" => 48_000,
             "chunks" => 2,
             "character_cost" => 5
           } = Jason.decode!(log.response_body)

    assert Replays.replay_blocker(log) == :speech_synthesis
    assert Decimal.equal?(log.list_cost_usd, "0.0004")
    conn = speech(%{ctx | conn: put_req_header(ctx.conn, "x-dodo-capture-audio", "output")})
    assert response(conn, 200) == pcm

    assert %{side: "output", duration_ms: 1000, wav: <<"RIFF", _::binary-size(40), ^pcm::binary>>} =
             Repo.one!(VoiceClip)

    clip = Repo.one!(VoiceClip)
    {:ok, view, _} = live(log_in_user(build_conn(), ctx.user), ~p"/logs/#{clip.log_id}")
    assert has_element?(view, "audio[src='/logs/#{clip.log_id}/audio/output']")
    assert render(view) =~ "Synthesized speech"
  end

  test "stops relaying on a failed write and records an incomplete clip", ctx do
    assert {:ok, _} = enable(ctx)
    router = Routers.get_router_by_api_key(ctx.key)

    Req.Test.stub(__MODULE__, fn conn ->
      conn = conn |> put_resp_content_type("audio/pcm") |> send_chunked(200)
      {:ok, conn} = chunk(conn, "AA")
      {:ok, conn} = chunk(conn, "BB")
      conn
    end)

    alias DodoRouter.Proxy.Speech

    assert {:ok, speech} =
             Speech.prepare(
               router,
               Map.new(@params, fn {key, value} -> {to_string(key), value} end)
             )

    result =
      Speech.stream(speech, fn :connected, "AA", _ -> {:error, :closed} end, :connected, true)

    assert result.status == "cancelled"
    assert result.chunks == 1

    assert {:ok, log} =
             Speech.log(speech, result, %{router_id: router.id, request_id: Ecto.UUID.generate()})

    assert log.http_status == 499
    assert log.status == "error"
    assert is_nil(log.list_cost_usd)
    assert Jason.decode!(log.response_body)["audio_capture"] == %{"output" => "partial"}
  end

  test "unknown model cost stays missing and preview truncation leaves streamed bytes intact",
       ctx do
    assert {:ok, _} = enable(ctx)
    pcm = :binary.copy(<<0>>, 2_097_154)

    Req.Test.stub(__MODULE__, fn conn ->
      conn |> put_resp_content_type("audio/pcm") |> send_resp(200, pcm)
    end)

    capture = put_req_header(ctx.conn, "x-dodo-capture-audio", "output")

    assert response(speech(%{ctx | conn: capture}, %{@params | model: "future_model"}), 200) ==
             pcm

    assert byte_size(Repo.one!(VoiceClip).wav) == 2_097_152 + 44
    log = Repo.one!(RequestLog)
    assert is_nil(log.list_cost_usd)
    assert Jason.decode!(log.response_body)["audio_capture"] == %{"output" => "partial"}
    {:ok, view, _} = live(log_in_user(ctx.conn, ctx.user), ~p"/logs/#{log.id}")
    assert has_element?(view, "audio[src='/logs/#{log.id}/audio/output']")
    assert render(view) =~ "Synthesized speech"
  end

  test "Walkbot settings and native streaming fields survive translation", ctx do
    assert {:ok, _} = enable(ctx)

    options = %{
      "voice_settings" => %{
        "stability" => 0.47,
        "similarity_boost" => 0.76,
        "speed" => 0.95,
        "use_speaker_boost" => false
      },
      "language_code" => "en",
      "seed" => 0,
      "previous_text" => "Before",
      "next_text" => nil,
      "previous_request_ids" => ["abc"],
      "next_request_ids" => ["def"],
      "pronunciation_dictionary_locators" => [
        %{"pronunciation_dictionary_id" => "abc", "version_id" => "v1"}
      ],
      "apply_text_normalization" => "off",
      "apply_language_text_normalization" => false,
      "use_pvc_as_ivc" => false,
      "audio_effects" => %{"pan" => 0}
    }

    Req.Test.stub(__MODULE__, fn upstream ->
      assert fetch_query_params(upstream).query_params == %{
               "output_format" => "pcm_24000",
               "enable_logging" => "false",
               "optimize_streaming_latency" => "0"
             }

      {:ok, body, upstream} = read_body(upstream)

      assert Jason.decode!(body) ==
               Map.merge(options, %{"model_id" => "eleven_flash_v2_5", "text" => "Story time"})

      upstream
      |> put_resp_header("character-cost", "5")
      |> put_resp_header("request-id", "eleven-123")
      |> put_resp_content_type("audio/pcm")
      |> send_resp(200, "AB")
    end)

    conn =
      speech(
        %{
          ctx
          | path:
              ctx.path <>
                "?output_format=pcm_24000&enable_logging=false&optimize_streaming_latency=0"
        },
        Map.merge(@params, options)
      )

    assert response(conn, 200) == "AB"
    assert get_resp_header(conn, "character-cost") == ["5"]
    assert get_resp_header(conn, "x-dodo-input-characters") == ["10"]
    assert get_resp_header(conn, "request-id") == ["eleven-123"]
    log = Repo.one!(RequestLog)
    assert Jason.decode!(log.request_body)["voice_settings"] == options["voice_settings"]

    assert %{"characters" => 10, "character_cost" => 5, "output_format" => "pcm_24000"} =
             Jason.decode!(log.response_body)
  end

  test "native names and compressed formats stream without treating bytes as PCM", ctx do
    assert {:ok, _} = enable(ctx)

    Req.Test.stub(__MODULE__, fn upstream ->
      assert upstream.query_string == "output_format=mp3_44100_128"
      assert upstream.request_path == "/v1/text-to-speech/voice-42/stream"

      upstream
      |> put_resp_header("character-cost", "invalid")
      |> put_resp_content_type("audio/mpeg")
      |> send_resp(200, "odd")
    end)

    conn =
      speech(%{ctx | conn: put_req_header(ctx.conn, "x-dodo-capture-audio", "output")}, %{
        text: "Story time",
        voice_id: "voice-42",
        model_id: "eleven_flash_v2_5",
        output_format: "mp3_44100_128"
      })

    assert response(conn, 200) == "odd"
    assert get_resp_header(conn, "content-type") == ["audio/mpeg"]
    assert get_resp_header(conn, "character-cost") == []
    assert Repo.aggregate(VoiceClip, :count) == 0

    assert %{"duration_ms" => nil, "character_cost" => nil} =
             Jason.decode!(Repo.one!(RequestLog).response_body)
  end

  test "native text defaults the model and preserves fractional usage on an interruptible stream",
       ctx do
    assert {:ok, _} = enable(ctx)

    Req.Test.stub(__MODULE__, fn upstream ->
      {:ok, body, upstream} = read_body(upstream)
      assert Jason.decode!(body) == %{"text" => "A", "model_id" => "eleven_multilingual_v2"}

      upstream
      |> put_resp_header("character-cost", "0.5")
      |> put_resp_content_type("audio/pcm")
      |> send_resp(200, "AB")
    end)

    conn =
      speech(%{ctx | conn: put_req_header(ctx.conn, "x-dodo-cancel-id", Ecto.UUID.generate())}, %{
        voice_id: "voice-42",
        text: "A"
      })

    assert response(conn, 200) == "AB"
    assert get_resp_header(conn, "character-cost") == ["0.5"]
    assert Jason.decode!(Repo.one!(RequestLog).response_body)["character_cost"] == 0.5
  end

  test "rejects conflicting, malformed or transport fields before sending", ctx do
    assert {:ok, _} = enable(ctx)

    for extra <- [
          %{text: "different"},
          %{voice_settings: []},
          %{output_format: "mp3_44100_128"},
          %{headers: %{}},
          %{seed: -1},
          %{enable_logging: "false"}
        ] do
      assert json_response(speech(ctx, Map.merge(@params, extra)), 400)["error"]
    end

    assert json_response(speech(%{ctx | path: ctx.path <> "?output_format=bad"}), 400)["error"]
    assert Repo.aggregate(RequestLog, :count) == 0
  end

  test "the same router key can interrupt synthesis before provider headers", ctx do
    assert {:ok, _} = enable(ctx)
    owner = self()

    Req.Test.stub(__MODULE__, fn upstream ->
      assert get_req_header(upstream, "x-dodo-cancel-id") == []
      send(owner, {:waiting, self()})

      receive do
        :unexpected -> send_resp(upstream, 500, "")
      end
    end)

    id = Ecto.UUID.generate()

    task =
      Task.async(fn ->
        speech(%{ctx | conn: put_req_header(ctx.conn, "x-dodo-cancel-id", id)})
      end)

    assert_receive {:waiting, worker}, 3000
    ref = Process.monitor(worker)

    cancel = fn key ->
      build_conn()
      |> put_req_header("authorization", "Bearer " <> key)
      |> post(ctx.path <> "/cancel", %{"cancel_id" => id})
    end

    assert response(cancel.("invalid"), 401)
    scope = DodoRouter.Accounts.Scope.for_user(ctx.user)
    {:ok, _, other} = Routers.create_api_key(scope, ctx.router.id, %{name: "Other"})
    assert response(cancel.(other), 202)
    refute_receive {:DOWN, ^ref, _, _, _}, 50
    assert response(cancel.(ctx.key), 202)
    assert_receive {:DOWN, ^ref, _, _, _}, 2000
    assert json_response(Task.await(task), 499)["error"]
    log = Repo.one!(RequestLog)
    assert log.http_status == 499

    assert %{"status" => "cancelled", "characters" => 10, "character_cost" => nil, "bytes" => 0} =
             Jason.decode!(log.response_body)
  end

  test "cancelling between chunks closes the upstream socket and keeps reported usage", ctx do
    assert {:ok, _} = enable(ctx)
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listener)
    Application.put_env(:dodo_router, :speech_req_options, url: "http://127.0.0.1:#{port}/stream")

    {:ok, request} =
      DodoRouter.Proxy.Speech.prepare(
        Routers.get_router_by_api_key(ctx.key),
        Jason.decode!(Jason.encode!(@params))
      )

    owner = self()
    topic = "test:" <> Ecto.UUID.generate()

    task =
      Task.async(fn ->
        DodoRouter.Proxy.Speech.stream(
          request,
          fn _, chunk, info ->
            send(owner, {:audio, chunk, info.character_cost})
            {:ok, :written}
          end,
          nil,
          true,
          topic
        )
      end)

    {:ok, socket} = :gen_tcp.accept(listener, 3000)
    :gen_tcp.close(listener)
    :ok = :inet.setopts(socket, packet: :line)

    headers =
      Stream.repeatedly(fn ->
        {:ok, line} = :gen_tcp.recv(socket, 0, 3000)
        line
      end)
      |> Enum.take_while(&(&1 != "\r\n"))

    assert Enum.any?(headers, &String.starts_with?(&1, "POST /stream"))
    :ok = :inet.setopts(socket, packet: :raw)
    {:ok, _} = :gen_tcp.recv(socket, byte_size(Jason.encode!(request.json)), 3000)

    :ok =
      :gen_tcp.send(
        socket,
        "HTTP/1.1 200 OK\r\ncontent-type: audio/pcm\r\ncharacter-cost: 5\r\ntransfer-encoding: chunked\r\n\r\n2\r\nAB\r\n"
      )

    assert_receive {:audio, "AB", 5}, 3000
    Phoenix.PubSub.broadcast(DodoRouter.PubSub, topic, {:cancel_speech, topic})

    assert %{http: 499, status: "cancelled", bytes: 2, character_cost: 5, target: :written} =
             Task.await(task)

    assert {:error, :closed} = :gen_tcp.recv(socket, 0, 3000)
  end

  test "a provider refusal never leaks provider data and is recorded as failed", ctx do
    assert {:ok, _} = enable(ctx)

    Req.Test.stub(__MODULE__, fn upstream ->
      send_resp(upstream, 429, "private upstream response")
    end)

    conn = speech(ctx)
    refute response(conn, 429) =~ "private upstream"
    log = Repo.one!(RequestLog)
    assert log.status == "error"
    assert is_nil(log.ttfb_ms)
    assert is_nil(log.list_cost_usd)
    refute log.response_body =~ "private upstream"
    assert Repo.aggregate(VoiceClip, :count) == 0
  end
end
