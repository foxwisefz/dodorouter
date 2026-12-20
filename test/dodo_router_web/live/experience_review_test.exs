defmodule DodoRouterWeb.ExperienceReviewTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest
  alias DodoRouterWeb.ExperienceReview

  defp run(n, label, attrs \\ %{}) do
    Map.merge(
      %{
        "id" => "#{n}-#{label}",
        "label" => "#{n}-#{label}",
        "scenario" => n,
        "ratings" => [],
        "audio" => true,
        "first_audio_ms" => 250,
        "status" => "completed",
        "name" => "Secret model",
        "error" => "Private provider error"
      },
      attrs
    )
  end

  defp review(runs, status \\ "completed") do
    render_component(&ExperienceReview.review/1,
      exp: %{"id" => "trial", "runs" => runs, "status" => status}
    )
    |> LazyHTML.from_fragment()
  end

  defp exists?(doc, selector), do: Enum.any?(LazyHTML.query(doc, selector))

  test "incomplete scenarios stay inspectable but are excluded from voting and progress" do
    doc =
      review(
        [run(1, "A"), run(1, "B", %{"status" => "failed"}), run(2, "A"), run(2, "B")],
        "failed"
      )

    assert exists?(doc, "#scenario-1[hidden]")
    refute exists?(doc, "#scenario-1 [phx-click=prefer]")
    assert exists?(doc, "#scenario-2:not([hidden]) [data-play][aria-keyshortcuts=A]")
    assert exists?(doc, "#scenario-2 #prefer-2-B")
    text = LazyHTML.text(doc)
    assert text =~ "0 of 1 reviewed"
    assert text =~ "1 incomplete"
    refute text =~ "Secret model"
    refute text =~ "Private provider error"
  end

  test "pending scenarios wrap around gaps and ignore ties already saved" do
    tied = %{"ratings" => [%{"source" => "preference", "choice" => "tie"}]}

    doc =
      review([
        run(1, "A"),
        run(1, "B"),
        run(2, "A", tied),
        run(2, "B", tied),
        run(4, "A"),
        run(4, "B")
      ])

    assert exists?(doc, "#scenario-1 [data-next][data-open='4']")
    assert exists?(doc, "#scenario-4 [data-next][data-open='1']")
    assert exists?(doc, "#tie-2[aria-pressed=true]")
    assert LazyHTML.text(doc) =~ "1 of 3 reviewed"
  end

  test "text comparisons need both outputs and no audio instructions" do
    text = %{"audio" => false, "output" => "One afternoon."}

    doc =
      review([
        run(1, "A", text),
        run(1, "B", text),
        run(2, "A", text),
        run(2, "B", %{text | "output" => " "})
      ])

    assert exists?(doc, "#scenario-1 [phx-click=prefer]")
    refute exists?(doc, "#scenario-2 [phx-click=prefer]")
    refute exists?(doc, "[data-play]")
    refute LazyHTML.text(doc) =~ "speech"
  end

  test "finished review offers an explicit reveal, without auto-revealing" do
    doc =
      review([
        run(1, "A", %{"ratings" => [%{"source" => "preference", "choice" => "preferred"}]}),
        run(1, "B")
      ])

    assert exists?(doc, "#pipeline-reveal[phx-click=reveal]")
    assert LazyHTML.text(doc) =~ "Review complete"
    refute exists?(doc, "[data-next]")
  end

  test "cancelled, unpaired and empty trials can be revealed without suggesting a vote" do
    for doc <- [
          review([], "failed"),
          review([run(1, "A")]),
          review([run(1, "A"), run(1, "B")], "cancelled")
        ] do
      assert exists?(doc, "#pipeline-reveal")
      refute exists?(doc, "[phx-click=prefer]")
      refute LazyHTML.text(doc) =~ "Review complete"
    end
  end
end
