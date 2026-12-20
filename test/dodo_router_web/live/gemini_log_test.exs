defmodule DodoRouterWeb.GeminiLogTest do
  use DodoRouterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  alias DodoRouter.{LogsFixtures, RoutersFixtures}

  setup :register_and_log_in_user

  setup %{user: user} do
    {router, _} = RoutersFixtures.router_fixture(user)
    %{router: router}
  end

  test "owner-only playback on log with no preloading", ctx do
    log = turn(ctx.router, %{"audio_capture" => %{"output" => "saved"}})
    href = "/logs/#{log.id}/audio/output"

    {:ok, view, _} = live(ctx.conn, "/logs/#{log.id}")
    assert has_element?(view, "audio[controls][preload=none][src='#{href}']")
    refute has_element?(view, "audio[src$='/input']")

    DodoRouter.Repo.insert_all(DodoRouter.Logs.VoiceClip, [
      %{log_id: log.id, side: "output", wav: "RIFFexample"}
    ])

    conn = get(ctx.conn, href)
    assert response(conn, 200) == "RIFFexample"
    assert get_resp_header(conn, "content-type") == ["audio/wav"]
    assert get_resp_header(conn, "cache-control") == ["private, no-store"]
    assert response(ctx.conn |> put_req_header("range", "bytes=0-3") |> get(href), 206) == "RIFF"
    assert response(ctx.conn |> put_req_header("range", "bytes=-3") |> get(href), 206) == "ple"
    assert response(ctx.conn |> put_req_header("range", "bytes=11-") |> get(href), 416) == ""
    assert response(get(ctx.conn, "/logs/#{log.id}/audio/input"), 404)
    other = DodoRouter.AccountsFixtures.user_fixture()
    assert response(build_conn() |> log_in_user(other) |> get(href), 404)
    assert redirected_to(get(build_conn(), href)) == "/users/log-in"
  end

  test "individual Gemini turns show their system prompt before the transcript, including Playground",
       ctx do
    log =
      LogsFixtures.log_fixture(ctx.router, %{
        final_provider: "google",
        call_type: "realtime",
        traffic_type: "playground",
        request_body: prompt(["Answer concisely"]),
        response_body: Jason.encode!(%{"transcript" => %{"output" => "Hi"}})
      })

    {:ok, view, _} = live(ctx.conn, ~p"/logs/#{log.id}")
    assert has_element?(view, "#gemini-system-prompt summary", "System prompt")
    assert has_element?(view, "#gemini-system-prompt pre", "Answer concisely")
    assert has_element?(view, "#gemini-system-prompt ~ #voice-transcript", "Hi")

    for attrs <- [%{status: "error"}, %{final_provider: "openai"}] do
      other = turn(ctx.router, %{}, attrs)
      {:ok, other_view, _} = live(ctx.conn, ~p"/logs/#{other.id}")
      refute has_element?(other_view, "#gemini-system-prompt")
    end
  end

  defp prompt(texts) do
    Jason.encode!(%{
      "setup" => %{"systemInstruction" => %{"parts" => Enum.map(texts, &%{"text" => &1})}}
    })
  end

  defp turn(router, body, attrs \\ %{}) do
    LogsFixtures.log_with_session(
      router,
      "voice",
      Map.merge(
        %{
          final_provider: "google",
          call_type: "realtime",
          response_body: Jason.encode!(Map.put_new(body, "status", "completed"))
        },
        attrs
      )
    )
  end
end
