defmodule DodoRouterWeb.SessionLive.VoiceDetailsTest do
  use DodoRouter.DataCase, async: true

  import Phoenix.LiveViewTest

  alias DodoRouter.{AccountsFixtures, Logs, LogsFixtures, RoutersFixtures}
  alias DodoRouterWeb.SessionLive.VoiceDetails

  setup do
    {router, _} = AccountsFixtures.user_fixture() |> RoutersFixtures.router_fixture()
    %{router: router}
  end

  test "reported zero cost and an exact token split include the plan's API equivalent", %{
    router: router
  } do
    log(router, %{
      estimated_cost_usd: Decimal.new(0),
      list_cost_usd: Decimal.new("1.25"),
      prompt_tokens: 20125,
      completion_tokens: 3521,
      total_tokens: 23646
    })

    doc = render_details(router)
    assert text(doc, "#session-cost") =~ "$0"
    assert text(doc, "#session-cost") =~ "$1.25 at API rates"
    assert text(doc, "#session-tokens") =~ "23,646"
    assert text(doc, "#session-token-split") =~ "20,125"
    assert text(doc, "#session-token-split") =~ "3,521"
  end

  test "missing usage stays unknown, and partial totals name their coverage", %{router: router} do
    log(router, %{total_tokens: nil, prompt_tokens: nil, completion_tokens: nil})
    missing = render_details(router)
    assert text(missing, "#session-cost") =~ "Unavailable"
    assert text(missing, "#session-tokens") =~ "Unavailable"
    refute text(missing, "#session-cost") =~ "$0"
    log(router, %{estimated_cost_usd: Decimal.new("0.5"), total_tokens: 125})
    partial = render_details(router)
    assert text(partial, "#session-cost") =~ "1 of 2 requests"
    assert text(partial, "#session-tokens") =~ "1 of 2 requests"
    assert LazyHTML.query(partial, "#session-token-split") |> Enum.empty?()
  end

  test "turn links use page numbering and distinguish interrupted speech from failed requests", %{
    router: router
  } do
    interrupted =
      log(router, %{
        response_body:
          Jason.encode!(%{status: "interrupted", transcript: %{input: "private text"}})
      })

    fallback =
      log(router, %{status: "fallback", response_body: Jason.encode!(%{status: "completed"})})

    turns = VoiceDetails.turn_index([interrupted, fallback], 100)
    refute inspect(turns) =~ "private text"
    doc = render_details(router, turns: turns)
    assert text(doc, ~s(a[href="#turn-#{interrupted.id}"])) =~ "101"

    assert LazyHTML.attribute(
             LazyHTML.query(doc, ~s(a[href="#turn-#{interrupted.id}"])),
             "aria-label"
           ) == ["Turn 101, interrupted"]

    assert text(doc, ~s(a[href="#turn-#{fallback.id}"])) =~ "102"
    assert text(doc, "#session-success") =~ "2 of 2"
    assert text(doc, "#turn-index") =~ "Interrupted"
    assert LazyHTML.query(doc, "#session-latency") |> Enum.empty?()
  end

  test "mixed sessions retain measured request latency without voice navigation", %{
    router: router
  } do
    log(router, %{})
    LogsFixtures.log_with_session(router, "voice", %{latency_ms: 510})
    doc = render_details(router, latency_percentiles: %{p50: 510, p95: 510})
    assert text(doc, "#session-latency") =~ "510 ms"
    assert LazyHTML.query(doc, "#turn-index") |> Enum.empty?()
  end

  defp log(router, attrs) do
    LogsFixtures.log_with_session(
      router,
      "voice",
      Map.merge(%{call_type: "realtime", final_provider: "google"}, attrs)
    )
  end

  defp render_details(router, attrs \\ []) do
    render_component(
      &VoiceDetails.panel/1,
      Keyword.merge([stats: Logs.session_stats(router, "voice"), turns: []], attrs)
    )
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()
end
