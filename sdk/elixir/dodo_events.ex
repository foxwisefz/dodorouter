defmodule DodoEvents do
  @moduledoc """
  Prepare application observations at the point of capture.
  Send batches on a backend worker with your own HTTP transport.
  """
  def prepare(name, attrs \\ %{}, links \\ []) when is_binary(name) and is_map(attrs) do
    links
    |> Keyword.take([:request_id, :span_id, :parent_span_id, :cause_id])
    |> Map.new(fn {k, v} -> {Atom.to_string(k), v} end)
    |> Map.merge(%{
      "name" => name,
      "attributes" => attrs,
      "event_id" =>
        Keyword.get_lazy(links, :event_id, fn ->
          Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
        end),
      "occurred_at" =>
        Keyword.get_lazy(links, :occurred_at, fn ->
          DateTime.utc_now() |> DateTime.to_iso8601()
        end)
    })
  end

  def batch(session_id, events)
      when is_binary(session_id) and is_list(events) and length(events) in 1..100 do
    %{"session_id" => session_id, "events" => events}
  end
end
