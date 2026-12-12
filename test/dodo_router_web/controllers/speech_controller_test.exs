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

    result = Speech.stream(speech, fn :connected, "AA" -> {:error, :closed} end, :connected, true)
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
