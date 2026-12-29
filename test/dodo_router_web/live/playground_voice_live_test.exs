defmodule DodoRouterWeb.PlaygroundVoiceLiveTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{ProvidersFixtures, RoutersFixtures}
  alias DodoRouter.Proxy.RealtimeLog

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router}
  end

  test "selecting a native model replaces the composer with microphone controls", ctx do
    google = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    openai = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "openai"})
    {:ok, view, _} = live(ctx.conn, ~p"/playground")

    for {key, model, protocol} <- [
          {google, "gemini-3.8-live", "gemini"},
          {google, "gemini-4-live", "gemini"},
          {google, "gemini-live-1", "gemini"},
          {google, "gemini-live-duplex-1", "gemini"},
          {openai, "gpt-realtime-2.1", "openai"}
        ] do
      pick(view, key, model)

      if model == "gemini-live-duplex-1",
        do: assert(has_element?(view, "#playground-voice-panel", "including silence"))

      assert has_element?(view, ~s(#playground-model-options option[value="#{model}"]))
      assert has_element?(view, "#playground-chat-panel[hidden]")
      assert has_element?(view, "#playground-voice-panel:not([hidden]) #playground-start-voice")
      assert has_element?(view, "#playground-stop-voice[disabled]")

      assert has_element?(view, "#voice-capture option[value='off'][selected]") ==
               (protocol == "gemini")

      assert has_element?(view, ~s([phx-hook="PlaygroundVoice"][data-protocol="#{protocol}"]))

      assert %{"router_id" => router_id, "model" => ^model, "provider_key_id" => key_id} =
               voice_params(view)

      assert router_id == ctx.router.id and key_id == key.id
      render_submit(view, "send", %{"composer" => %{"text" => "stale submit"}})
      refute has_element?(view, "#playground-thread [data-role=user]")
    end

    pick(view, openai, "gpt-audio-1.5")
    assert has_element?(view, "#playground-voice-panel[hidden]")
    assert has_element?(view, "#playground-chat-panel:not([hidden]) #playground-send")
  end

  test "shows a log from this page and clears voice results when the logging router changes",
       ctx do
    key = ProvidersFixtures.provider_key_fixture(ctx.user, %{provider_slug: "google"})
    {other, _} = RoutersFixtures.router_fixture(ctx.user)
    {:ok, view, _} = live(ctx.conn, ~p"/playground?router_id=#{ctx.router.id}")
    pick(view, key, "gemini-3.8-live")

    id = Ecto.UUID.generate()

    summary = %{
      id: id,
      router_id: ctx.router.id,
      model: "gemini-3.8-live",
      status: "success",
      total_tokens: 12,
      cost_usd: nil
    }

    topic = RealtimeLog.playground_topic(ctx.router.id, voice_params(view)["playground_id"])
    Phoenix.PubSub.broadcast(DodoRouter.PubSub, topic, {:playground_voice_log, summary})
    assert has_element?(view, ~s(#playground-voice-turns a[href="/logs/#{id}"]))
    assert has_element?(view, "#playground-voice-turns span", "12 tokens")

    render_patch(view, ~p"/playground?router_id=#{other.id}")
    assert voice_params(view)["router_id"] == other.id
    refute has_element?(view, ~s(#playground-voice-turns a[href="/logs/#{id}"]))
  end

  defp pick(view, key, model) do
    form(view, "#playground-form", target: %{provider_key_id: key.id}) |> render_change()

    form(view, "#playground-form", target: %{provider_key_id: key.id, model: model})
    |> render_change()
  end

  defp voice_params(view) do
    [url] =
      view
      |> render()
      |> LazyHTML.from_fragment()
      |> LazyHTML.query(~s([phx-hook="PlaygroundVoice"]))
      |> LazyHTML.attribute("data-url")

    %URI{path: "/playground/voice", query: query} = URI.parse(url)
    URI.decode_query(query)
  end
end
