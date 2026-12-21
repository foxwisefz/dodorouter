defmodule DodoRouterWeb.WaitBreakdownTest do
  use DodoRouterWeb.ConnCase, async: true
  import Phoenix.LiveViewTest

  alias DodoRouter.{
    Accounts.Scope,
    Applications,
    LogsFixtures,
    RoutersFixtures,
    Traces.Events,
    Repo
  }

  setup :register_and_log_in_user

  setup %{user: user} do
    {a, _} = RoutersFixtures.router_fixture(user)
    {b, _} = RoutersFixtures.router_fixture(user)
    {:ok, app} = Applications.save(Scope.for_user(user), nil, "Story", [a.id, b.id])
    %{a: a, b: b, app: app}
  end

  defp log(router, finish, attrs) do
    entry = LogsFixtures.log_with_session(router, "story", attrs)

    Repo.update!(
      Ecto.Changeset.change(entry,
        inserted_at: DateTime.add(~U[2026-11-01 01:00:00.000000Z], finish, :millisecond)
      )
    )
  end

  test "overlap is preserved and playback stays separate from synthesis", c do
    writer =
      log(c.a, 5000, %{
        latency_ms: 5000,
        request_headers: Jason.encode!([["x-dodo-span-id", "author"]])
      })

    speech =
      log(c.b, 6000, %{
        latency_ms: 2700,
        call_type: "speech",
        request_headers: Jason.encode!([["x-dodo-parent-span-id", "author"]]),
        response_body: Jason.encode!(%{first_audio_ms: 900})
      })

    Events.ingest(
      c.b,
      [%{"name" => "playback.started", "occurred_at" => "2026-11-01T01:00:04.600Z"}],
      "story"
    )

    {:ok, v, _} = live(c.conn, "/sessions/story/timeline")
    assert has_element?(v, "#wait-audio", "4.2 s")
    assert has_element?(v, "#wait-playback", "4.6 s")
    assert has_element?(v, "#wait-story", "3.3 s")
    assert has_element?(v, "#wait-story", "900 ms")
    assert has_element?(v, "#stage-#{writer.id}", "5 s")
    assert has_element?(v, "#stage-#{speech.id}", "2.7 s")
  end

  test "incident request remains visible in a long trace and inspectors preserve the return path",
       c do
    for i <- 1..10, do: log(c.a, i * 1000, %{})
    target = log(c.b, 12000, %{call_type: "speech", ttfb_ms: 30})

    params = %{
      "application_id" => c.app.id,
      "request_id" => target.id,
      "router_id" => c.b.id,
      "page" => "2",
      "first" => "2026-11-01",
      "last" => "2026-11-02",
      "q" => "abc"
    }

    path = ~p"/sessions/story/timeline?#{params}"
    {:ok, v, _} = live(c.conn, path <> "&unsafe=1")
    assert has_element?(v, "#stage-#{target.id}[data-focused=true]")
    assert has_element?(v, "#conversation-player[data-request-id='#{target.id}']")
    assert has_element?(v, "#wait-audio", "Not recorded")
    assert has_element?(v, "#wait-story", "No linked writer")

    back =
      ~p"/applications/#{c.app.id}?#{Map.take(params, ~w(first last router_id page))}" <>
        "#investigation"

    assert has_element?(v, "#conversation-back[href='#{back}']")

    to =
      ~p"/logs/#{target.id}?#{%{"application_id" => c.app.id, "return_to" => path <> "#stage-#{target.id}"}}"

    assert has_element?(v, "#stage-#{target.id}[href='#{to}']")
  end

  test "a live audio event counts but an app event with the same name does not", c do
    log(c.a, 6000, %{
      call_type: "realtime",
      latency_ms: 6000,
      response_body: Jason.encode!(%{timeline: [%{type: "first_reply_audio", offset_ms: 1100}]})
    })

    Events.ingest(
      c.b,
      [%{"name" => "first_reply_audio", "occurred_at" => "2026-11-01T01:00:00.100Z"}],
      "story"
    )

    {:ok, v, _} = live(c.conn, "/sessions/story/timeline")
    assert has_element?(v, "#wait-audio", "1.1 s")
    assert has_element?(v, "#wait-playback", "Not recorded")
  end
end
