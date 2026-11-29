defmodule DodoRouterWeb.PlaygroundChatAudioTest do
  use DodoRouterWeb.ConnCase, async: false
  import Phoenix.LiveViewTest

  alias DodoRouter.{Models, ProvidersFixtures, Repo, RoutersFixtures}
  alias DodoRouter.Logs.RequestLog

  # Three MPEG audio frames of mono silence at 8 kHz.
  @mp3 "/+MYxAAAAANIAAAAAExBTUUzLjEwMFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV" <>
         "/+MYxDsAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV" <>
         "/+MYxHYAAANIAAAAAFVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVV"
  @wav Base.decode64!("UklGRigAAABXQVZFZm10IBAAAAABAAEAgD4AAAB9AAACABAAZGF0YQQAAAABAAIA")
  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    key = ProvidersFixtures.provider_key_fixture(user, %{provider_slug: "openai"})
    previous = Req.default_options()
    on_exit(fn -> Req.default_options(previous) end)
    Req.default_options(adapter: __MODULE__, retry: false)
    %{router: router, key: key}
  end

  test "an audio-only question reaches the selected provider and its spoken answer plays in the thread",
       ctx do
    {:ok, view, _} = live(ctx.conn, ~p"/playground")
    pick(view, ctx.key, "gpt-audio-1.5")
    assert has_element?(view, "#playground-attach-audio")
    assert has_element?(view, "#playground-spoken-reply")

    view
    |> file_input("#playground-composer", :audio, [
      %{name: "prompt.wav", content: @wav, type: "audio/wav"}
    ])
    |> render_upload("prompt.wav")

    assert has_element?(view, "#playground-pending-audio", "prompt.wav")
    send_turn(view, "", true)
    assert has_element?(view, "[data-role=user] audio[controls]")

    assert has_element?(
             view,
             ~s([data-role=assistant] audio[controls][src="data:audio/mpeg;base64,#{@mp3}"])
           )

    assert has_element?(view, "[data-role=assistant]", "I heard you")
    assert has_element?(view, "#playground-totals", "Cost unavailable")

    [log] = Repo.all(RequestLog)
    assert log.traffic_type == "playground"
    assert log.router_id == ctx.router.id
    assert log.final_model == "gpt-audio-1.5"
    [attempt] = log.attempted_steps
    assert attempt["provider_key_id"] == ctx.key.id
    body = Jason.decode!(attempt["outbound_body"])
    assert body["modalities"] == ["text", "audio"]
    assert body["audio"] == %{"format" => "mp3", "voice" => "alloy"}
    refute body["stream"]

    assert [%{"content" => [%{"type" => "input_audio", "input_audio" => audio}]}] =
             body["messages"]

    assert audio == %{"data" => Base.encode64(@wav), "format" => "wav"}
    assert has_element?(view, ~s(.playground-log-link[href="/logs/#{log.id}"]))

    pick(view, ctx.key, "gpt-text-only")
    refute has_element?(view, "#playground-attach-audio")
    send_turn(view, "again", false)
    assert Repo.aggregate(RequestLog, :count) == 1
    assert has_element?(view, "[data-role=assistant] audio")
    assert has_element?(view, "#playground-composer textarea", "again")
  end

  test "a spoken reply to typed text follows its own key by ID, and switches targets using its transcript",
       ctx do
    other =
      ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai", label: "second"})

    {:ok, view, _} = live(ctx.conn, ~p"/playground")
    pick(view, ctx.key, "gpt-audio-mini")
    send_turn(view, "say hi", true)
    send_turn(view, "once more", false)

    [followup] = matching_logs("once more")
    assert %{"audio" => %{"id" => "audio_123"}} = Enum.at(followup["messages"], 1)

    pick(view, other, "plain-text-model")
    refute has_element?(view, "#playground-spoken-reply")
    send_turn(view, "what did you say?", false)
    [switched] = matching_logs("what did you say?")

    assert Enum.at(switched["messages"], 1) == %{
             "role" => "assistant",
             "content" => "I heard you"
           }

    assert has_element?(view, "[data-role=assistant] audio[controls]")
  end

  test "directional controls respect catalog metadata and exclude Realtime models", ctx do
    {:ok, _} =
      Models.upsert_model(%{
        provider_slug: "openai",
        model_id: "listen",
        display_name: "Listen",
        supports_audio_input: true
      })

    {:ok, _} =
      Models.upsert_model(%{
        provider_slug: "openai",
        model_id: "gpt-realtime-2.1",
        display_name: "Realtime",
        supports_audio_input: true,
        supports_audio_output: true
      })

    {:ok, view, _} = live(ctx.conn, ~p"/playground")
    pick(view, ctx.key, "listen")
    assert has_element?(view, "#playground-attach-audio")
    refute has_element?(view, "#playground-spoken-reply")

    view
    |> file_input("#playground-composer", :audio, [
      %{name: "clip.mp3", content: Base.decode64!(@mp3), type: "audio/mpeg"}
    ])
    |> render_upload("clip.mp3")

    send_turn(view, "describe", false)
    assert has_element?(view, "[data-role=assistant]", "text reply")
    [attempt] = Repo.one!(RequestLog).attempted_steps
    request = Jason.decode!(attempt["outbound_body"])
    refute Map.has_key?(request, "modalities")

    assert %{"content" => [%{"type" => "text"}, %{"input_audio" => %{"format" => "mp3"}}]} =
             hd(request["messages"])

    pick(view, ctx.key, "gpt-realtime-2.1")
    refute has_element?(view, "#playground-attach-audio")
    refute has_element?(view, "#playground-spoken-reply")
  end

  test "an expired provider audio reference continues as text" do
    turn = %{
      role: :assistant,
      status: :done,
      text: "prior speech",
      provider_key_id: "same-key",
      audio: %{id: "expired", expires_at: System.system_time(:second) - 1}
    }

    request =
      DodoRouter.Playground.build_request([turn], "gpt-audio", audio_reference_key: "same-key")

    assert request["messages"] == [%{"role" => "assistant", "content" => "prior speech"}]
  end

  test "clips that exceed the remaining thread capacity keep only the provider reference" do
    audio = %{"data" => @mp3, "id" => "audio_123"}
    {retained, notice} = DodoRouter.Playground.Audio.from_response(audio, "mp3", 1)
    assert %{id: "audio_123", data: nil, bytes: 0} = retained
    assert notice =~ "limit"
  end

  defp pick(view, key, model) do
    view
    |> form("#playground-form", target: %{provider_key_id: key.id, model: ""})
    |> render_change()

    view
    |> form("#playground-form", target: %{provider_key_id: key.id, model: model})
    |> render_change()
  end

  defp send_turn(view, text, spoken?) do
    input =
      if has_element?(view, "#playground-spoken-reply"),
        do: %{text: text, spoken_reply: spoken?},
        else: %{text: text}

    view |> form("#playground-composer", composer: input) |> render_submit()
    render_async(view)
  end

  defp matching_logs(text) do
    for log <- Repo.all(RequestLog),
        request = Jason.decode!(log.request_body),
        List.last(request["messages"])["content"] == text,
        do: request
  end

  def run(req) do
    json = Jason.decode!(req.body)

    case json["modalities"] do
      ["text", "audio"] ->
        audio = %{
          "id" => "audio_123",
          "data" => @mp3,
          "transcript" => "I heard you",
          "expires_at" => System.system_time(:second) + 60
        }

        body = %{
          "choices" => [%{"message" => %{"audio" => audio, "role" => "assistant"}}],
          "usage" => %{"prompt_tokens" => 10, "completion_tokens" => 20, "total_tokens" => 30}
        }

        {req, Req.Response.new(status: 200, body: body)}

      _ ->
        sse =
          "data: " <>
            Jason.encode!(%{"choices" => [%{"delta" => %{"content" => "text reply"}}]}) <>
            "\n\ndata: [DONE]\n\n"

        {:halt, pair} = req.into.({:data, sse}, {req, Req.Response.new(status: 200)})
        pair
    end
  end
end
