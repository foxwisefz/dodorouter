defmodule DodoRouterWeb.RequestStream do
  @moduledoc "Refreshes a newest-first request list while retaining the DOM nodes of surviving rows."
  import Phoenix.LiveView, only: [stream: 4, stream_delete: 3, stream_insert: 4]

  def refresh(socket, name, previous_ids, rows) do
    ids = Enum.map(rows, & &1.id)
    kept = MapSet.intersection(MapSet.new(previous_ids), MapSet.new(ids))
    surviving = Enum.filter(previous_ids, &MapSet.member?(kept, &1))

    # An existing stream item updates in place. Reset only if the query actually
    # reordered existing rows (for example, a tie on their stored timestamps).
    if surviving == Enum.filter(ids, &MapSet.member?(kept, &1)) do
      socket =
        Enum.reduce(previous_ids -- surviving, socket, fn id, acc ->
          stream_delete(acc, name, %{id: id})
        end)

      rows
      |> Enum.with_index()
      |> Enum.reduce(socket, fn {row, index}, acc ->
        stream_insert(acc, name, row, at: index)
      end)
    else
      stream(socket, name, rows, reset: true)
    end
  end
end
