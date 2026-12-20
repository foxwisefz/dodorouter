defmodule DodoRouterWeb.RoutingDecision do
  use DodoRouterWeb, :html
  alias DodoRouterWeb.TrafficStudy

  @fields ~w(model provider provider_key_id reasoning_effort thinking_enabled temperature max_tokens plan_type)
  def rows(_, nil, _), do: []

  def rows(before, updated, keys) do
    steps =
      for i <- 0..(max(length(before.steps), length(updated.steps)) - 1)//1,
          a = Enum.at(before.steps, i, %{}),
          b = Enum.at(updated.steps, i, %{}),
          field <- @fields,
          a[field] != b[field] do
        name = if i == 0, do: "Primary", else: "Fallback #{i}"
        {name <> " · " <> label(field), value(a, field, keys), value(b, field, keys)}
      end

    if before.fail_on_context_overflow == updated.fail_on_context_overflow,
      do: steps,
      else:
        steps ++
          [
            {"Stop on context overflow", value(before.fail_on_context_overflow),
             value(updated.fail_on_context_overflow)}
          ]
  end

  defp label("provider_key_id"), do: "Connection"
  defp label(field), do: field |> String.replace("_", " ") |> String.capitalize()
  defp value(step, _, _) when map_size(step) == 0, do: "—"
  defp value(%{"provider_key_id" => nil}, "provider_key_id", _), do: "Unassigned"

  defp value(step, "provider_key_id", keys),
    do: Map.get(keys, step["provider_key_id"], "Unavailable")

  defp value(step, field, _), do: value(step[field])
  defp value(nil), do: "Default"
  defp value(false), do: "Off"
  defp value(true), do: "On"
  defp value(v), do: to_string(v)

  def summary(before, updated, keys) do
    case rows(before, updated, keys) do
      [{name, a, b} | rest] ->
        "#{name} · #{a} → #{b}" <> if(rest == [], do: "", else: " · +#{length(rest)} more")

      [] ->
        if updated, do: "Routing steps updated", else: "Previous configuration only"
    end
  end

  def diff(assigns) do
    ~H"""
    <div id="routing-diff" class="rounded-2xl border border-base-300 bg-base-100 overflow-hidden">
      <div class="grid grid-cols-3 gap-3 text-xs font-semibold bg-base-200/60 px-4 py-3">
        <span>Setting</span><span>{@left}</span><span>{@right}</span>
      </div>
      <div
        :for={{name, a, b} <- @rows}
        class="grid grid-cols-3 gap-3 border-t border-base-200 px-4 py-4 text-sm [overflow-wrap:anywhere]"
      >
        <span class="text-base-content/70">{name}</span><span>{a}</span><strong class="text-primary">{b}</strong>
      </div>
    </div>
    """
  end

  def evidence(assigns) do
    ~H"""
    <section
      :if={@row && @row["evidence"]}
      id="trial-evidence"
      class="space-y-3 rounded-2xl border border-base-300 bg-base-100 p-5"
    >
      <% e = @row["evidence"] %>
      <div class="flex flex-wrap items-center justify-between gap-2">
        <h2 class="font-semibold">Blind comparison · {@row["name"]}</h2>
        <span class="text-xs font-medium">{elem(TrafficStudy.decision(e["recommendation"]), 0)}</span>
      </div>
      <p class="text-sm">
        Challenger preferred in <strong>{@row["wins"]} of {@row["paired"]}</strong>
        reviewed pairs · {@row["ties"]} tied · {@row["losses"]} favored the recorded writer
      </p>
      <div class="grid gap-3 md:grid-cols-2">
        <TrafficStudy.matched_measure
          title={
            if e["wait"]["metric"] == "first_audio_ms",
              do: "First playable audio",
              else: "Time to finish"
          }
          measure={e["wait"]}
        />
        <TrafficStudy.matched_measure title="Estimated list cost per run" measure={e["cost"]} />
      </div>
      <p class="text-xs text-base-content/65">
        Matched examples from this experiment only. Streamed first audio excludes queue time.
      </p>
    </section>
    """
  end
end
